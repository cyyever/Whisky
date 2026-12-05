# Build and install Proton (vendor/proton-wine) x86_64 + native arm64 wineserver.
# Replaces scripts/build-proton-x86.sh.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")

if(FLAGON_IS_MACOS)
    set(ENV{PATH} "${BREW_PREFIX}/bin:$ENV{PATH}")
    flagon_require_clang23_wrappers()
    flagon_link_probe()
endif()
flagon_require_llvm_mingw()

set(_wine_src  "${VENDOR_DIR}/proton-wine")
set(_build_dir "${_wine_src}/build")

message(STATUS "=== Building Proton (proton-wine) x86_64 from ${_wine_src} ===")

if(NOT EXISTS "${_wine_src}/configure.ac")
    message(FATAL_ERROR "${_wine_src} not initialized. Run: git submodule update --init vendor/proton-wine")
endif()

# Keep only Wine locale resources matching Steam's supported languages (27 of 49 .po files).
set(_steam_wine_po
    bg.po cs.po da.po de.po el.po en.po en_US.po es.po fi.po fr.po
    hu.po it.po ja.po ko.po nb_NO.po nl.po pl.po pt_BR.po pt_PT.po
    ro.po ru.po sv.po th.po tr.po uk.po zh_CN.po zh_TW.po
)
list(LENGTH _steam_wine_po _po_count)
math(EXPR _po_last "${_po_count} - 1")
set(_po_content "SOURCES = \\\n")
foreach(_idx RANGE 0 ${_po_last})
    list(GET _steam_wine_po ${_idx} _po_file)
    if(_idx LESS _po_last)
        string(APPEND _po_content "\t${_po_file} \\\n")
    else()
        string(APPEND _po_content "\t${_po_file}\n")
    endif()
endforeach()
file(WRITE "${_wine_src}/po/Makefile.in" "${_po_content}")

flagon_require_tools(autoreconf python3 perl)

# Regenerate protocol, Vulkan and configure inputs from the submodule sources.
message(STATUS "=== Regenerating Wine build inputs (generator bootstrap) ===")
file(REMOVE "${_wine_src}/configure")
flagon_run(COMMAND ./tools/make_requests             WORKING_DIRECTORY "${_wine_src}")
flagon_run(COMMAND python3 dlls/winevulkan/make_vulkan WORKING_DIRECTORY "${_wine_src}")
flagon_run(COMMAND ./tools/make_specfiles            WORKING_DIRECTORY "${_wine_src}")
flagon_run(COMMAND autoreconf -f                     WORKING_DIRECTORY "${_wine_src}")

if(NOT EXISTS "${X86_DEPS}/.built")
    message(FATAL_ERROR "x86_64 libraries not found in ${X86_DEPS}. Build target 'x86-deps' first.")
endif()

# Keep the build tree for incremental builds. clean-proton removes it.
file(MAKE_DIRECTORY "${_build_dir}")

flagon_wine_clean_path(_clean_path)

if(FLAGON_IS_MACOS)
    set(_cc_base    "${CLANG23_BIN}/clang23-macos-x86_64")
    set(_cxx_base   "${CLANG23_BIN}/clangxx23-macos-x86_64")
    set(_pkg_config "${BREW_PREFIX}/bin/pkg-config")
    set(_make_name  "make")
    set(_default_tmpdir "/private/tmp")
else()
    find_program(_cc_base    NAMES clang23 clang cc REQUIRED)
    find_program(_cxx_base   NAMES clang++23 clang++ c++ REQUIRED)
    find_program(_pkg_config NAMES pkgconf pkg-config REQUIRED)
    find_program(_gmake_exe  NAMES gmake)
    if(_gmake_exe)
        set(_make_name "gmake")
    else()
        set(_make_name "make")
    endif()
    set(_default_tmpdir "/tmp")
endif()

if(DEFINED ENV{TMPDIR} AND NOT "$ENV{TMPDIR}" STREQUAL "")
    set(_tmpdir "$ENV{TMPDIR}")
else()
    set(_tmpdir "${_default_tmpdir}")
endif()

if(DEFINED ENV{WHISKY_CCACHE} AND NOT "$ENV{WHISKY_CCACHE}" STREQUAL "")
    set(_whisky_ccache_val "$ENV{WHISKY_CCACHE}")
else()
    set(_whisky_ccache_val "1")
endif()

if(USE_CCACHE)
    set(_cc_cmd  "ccache ${_cc_base} -std=gnu23")
    set(_cxx_cmd "ccache ${_cxx_base} -std=gnu++26")
    message(STATUS "=== Using ccache (WHISKY_CCACHE=0 to disable) ===")
else()
    set(_cc_cmd  "${_cc_base} -std=gnu23")
    set(_cxx_cmd "${_cxx_base} -std=gnu++26")
endif()

# Unified Rosetta 2 / x86-64-v3 + C23 auto-var zero-init flags driven by BUILD_TYPE.
set(_unix_cflags      "${WINE_UNIX_OPT_FLAGS} -fno-omit-frame-pointer -ftrivial-auto-var-init=zero ${X86_64_ARCH_FLAGS} -I${X86_DEPS}/include -I${X86_DEPS}/include/freetype2")
set(_i386_pe_cflags   "${WINE_PE_OPT_FLAGS} -ftrivial-auto-var-init=zero ${I386_ARCH_FLAGS}")
set(_x86_64_pe_cflags "${WINE_PE_OPT_FLAGS} -ftrivial-auto-var-init=zero ${X86_64_ARCH_FLAGS}")
set(_flags_sig        "bt=${BUILD_TYPE}|tc=clang23+llvm-mingw23|unix=${_unix_cflags}|i386=${_i386_pe_cflags}|x86_64=${_x86_64_pe_cflags}")
set(_flags_stamp    "${_build_dir}/.whisky-cflags")

if(EXISTS "${_build_dir}/Makefile")
    set(_cur_sig "")
    if(EXISTS "${_flags_stamp}")
        file(READ "${_flags_stamp}" _cur_sig)
        string(STRIP "${_cur_sig}" _cur_sig)
    endif()
    if(NOT "${_cur_sig}" STREQUAL "${_flags_sig}")
        message(STATUS "=== Wine toolchain/flags changed; wiping stale build tree (${_build_dir}) ===")
        file(REMOVE_RECURSE "${_build_dir}")
        file(MAKE_DIRECTORY "${_build_dir}")
    endif()
endif()

set(_unix_ldflags "-L${X86_DEPS}/lib")
set(_darwin_without_flags "")
if(FLAGON_IS_MACOS)
    # macOS uses CoreAudio, winemac.drv, CoreText, IOKit, and libSystem unwind.
    # Kept enabled on FreeBSD (which needs OSS, Wayland/X11, Fontconfig, devd/udev, libunwind).
    set(_darwin_without_flags
        --without-x
        --without-wayland
        --without-oss
        --without-fontconfig
        --without-dbus
        --without-udev
        --without-unwind
    )
    set(_unix_ldflags "${_unix_ldflags} -Wl,-dead_strip -Wl,-dead_strip_dylibs")
else()
    set(_unix_cflags  "${_unix_cflags} -ffunction-sections -fdata-sections")
    set(_unix_ldflags "${_unix_ldflags} -Wl,--gc-sections")
endif()

set(_clean_env_prefix /usr/bin/env -i
    "HOME=$ENV{HOME}"
    "TMPDIR=${_tmpdir}"
    "PATH=${_clean_path}"
    "WHISKY_CCACHE=${_whisky_ccache_val}"
)
set(_install_env_prefix /usr/bin/env
    "PATH=${_clean_path}"
    "WHISKY_CCACHE=${_whisky_ccache_val}"
)
if(FLAGON_IS_MACOS)
    set(_clean_env_prefix /usr/bin/arch -x86_64 ${_clean_env_prefix}
        "DEVELOPER_DIR=$ENV{DEVELOPER_DIR}"
        "MACOSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
    )
    set(_install_env_prefix /usr/bin/arch -x86_64 ${_install_env_prefix}
        "DEVELOPER_DIR=$ENV{DEVELOPER_DIR}"
        "MACOSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
    )
endif()

set(_pkg_cfg_dirs "${X86_DEPS}/lib/pkgconfig:${X86_DEPS}/share/pkgconfig:${FFMPEG_DIR}/lib/pkgconfig")

message(STATUS "=== Configuring Wine (x86_64) ===")
flagon_run(
    COMMAND ${_clean_env_prefix}
        "CC=${_cc_cmd}"
        "CXX=${_cxx_cmd}"
        "OBJC=${_cc_cmd}"
        "OBJCFLAGS=${_unix_cflags}"
        "PKG_CONFIG=${_pkg_config}"
        "PKG_CONFIG_PATH=${_pkg_cfg_dirs}"
        "PKG_CONFIG_LIBDIR=${_pkg_cfg_dirs}"
        "LDFLAGS=${_unix_ldflags}"
        "CFLAGS=${_unix_cflags}"
        "CXXFLAGS=${_unix_cflags} -fvisibility-inlines-hidden"
        "i386_CFLAGS=${_i386_pe_cflags}"
        "x86_64_CFLAGS=${_x86_64_pe_cflags}"
        "CPPFLAGS=-I${X86_DEPS}/include -I${X86_DEPS}/include/freetype2"
        ../configure
            --enable-archs=i386,x86_64
            --with-mingw=llvm-mingw
            --with-vulkan
            --without-gstreamer
            ${_darwin_without_flags}
            --disable-tests
            --disable-winedbg
            --without-usb
            --without-v4l2
            --without-gphoto
            --disable-win16
            --disable-winebth.sys
            --disable-clock
            --disable-eject
            --disable-msinfo32
            --disable-oleview
            --disable-progman
            --disable-tabtip
            --disable-uninstaller
            --disable-view
            --disable-whoami
            --disable-winefile
            --disable-winemine
            --disable-winver
            --disable-write
            --disable-wusa
            --disable-light.msstyles
            --disable-wordpad
            --disable-notepad
            --disable-winhlp32
            --disable-hh
            --disable-iexplore
            --disable-taskmgr
            --disable-twain_32
            --disable-twaindsm
            --disable-wiaservc
            --disable-printui
            --disable-spoolsv
            --disable-wineps.drv
            --disable-localspl
            --disable-xpsprint
            --disable-xpssvcs
            --disable-prntvpt
            --disable-sti
            --disable-tapi32
            --disable-rasapi32
            --disable-rasdlg
            --disable-mapi32
            --disable-winemapi
            --disable-winscard
            --disable-scarddlg
            --disable-ctapi32
            --disable-odbc32
            --disable-odbcbcp
            --disable-odbccp32
            --disable-odbccu32
            --disable-msado15
            --disable-oledb32
            --disable-msdasql
            --disable-activeds
            --disable-activeds.tlb
            --disable-adsldp
            --disable-adsldpc
            --disable-winsqlite3
            --disable-sapi
            --disable-windows.media.speech
            --disable-wmp
            --disable-wmplayer
            --disable-opencl
            --disable-qcap
            --disable-kerberos
            --disable-wscript
            --disable-cscript
            --disable-winemenubuilder
            --disable-dxdiag
            --disable-klist
            --disable-cabarc
            --disable-netstat
            --disable-msidb
            --disable-systeminfo
            --disable-schtasks
            --disable-wmic
            --disable-fsutil
            --disable-ngen
            --disable-mshtml
            --disable-mshtml.tlb
            --disable-npmshtml
            --disable-jscript
            --disable-vbscript
            --disable-scrrun
            --disable-wshom.ocx
            --disable-mshta
            --disable-ieproxy
            --disable-inetcomm
            --disable-msvcrtd
            --disable-crtdll
            --disable-msvcrt20
            --disable-msvcrt40
            --disable-msvcirt
            --disable-msvcp60
            --disable-msvcp70
            --disable-msvcp71
            --disable-msvcr70
            --disable-msvcr71
            --disable-msvcm80
            --disable-msvcm90
            --disable-msvcp120_app
            --disable-msvcr120_app
            --without-opencl
            --without-alsa
            --without-pulse
            --without-inotify
            --without-capi
            --without-sane
            --without-netapi
            --without-cups
            --without-krb5
            --without-gssapi
            --without-pcap
            --without-pcsclite
            --without-gettext
            --without-gettextpo
            --without-gcrypt
            --without-hwloc
            --without-piper
            --without-vosk
    WORKING_DIRECTORY "${_build_dir}"
)
if(FLAGON_IS_MACOS)
    file(READ "${_build_dir}/include/config.h" _wine_config_h)
    if(NOT _wine_config_h MATCHES "#define HAVE_MTLDEVICE_REGISTRYID 1")
        message(FATAL_ERROR
            "Proton configure failed to detect HAVE_MTLDEVICE_REGISTRYID! "
            "Check OBJC compiler wrapper in ${_build_dir}/config.log — without Metal GPU "
            "registry IDs winemac.drv returns 0 adapters and breaks display/DPI queries.")
    endif()
endif()
file(WRITE "${_flags_stamp}" "${_flags_sig}\n")

message(STATUS "=== Building C++26 runtime/media engine & x87-jit via CMake ===")
set(_cmake_build_dir "${BUILD_ROOT_DIR}/cmake")
if(NOT EXISTS "${_cmake_build_dir}/build.ninja")
    flagon_run(COMMAND "${CMAKE_COMMAND}" --preset default -S "${REPO_ROOT}")
endif()
flagon_run(
    COMMAND "${CMAKE_COMMAND}" --build "${_cmake_build_dir}"
            --target flagon-media flagon-wmqueue x87-jit -j "${BUILD_JOBS}"
)

# Wine's makedep does not track UNIX_LIBS or EXTRADLLFLAGS static archives as
# prerequisites; invalidate winedmo.so / wmvcore.dll whenever our C++26 .a
# libraries are newer so incremental Wine builds never silently ship stale code.
set(_media_lib  "${REPO_ROOT}/runtime/media/build/libflagon_media.a")
set(_ffmpeg_lib "${FFMPEG_DIR}/lib/libavcodec.a")
set(_wmq_32     "${REPO_ROOT}/runtime/media/build/libflagon_wmqueue-i386.a")
set(_wmq_64     "${REPO_ROOT}/runtime/media/build/libflagon_wmqueue-x86_64.a")
set(_winedmo_so "${_build_dir}/dlls/winedmo/winedmo.so")
set(_wmvcore_32 "${_build_dir}/dlls/wmvcore/i386-windows/wmvcore.dll")
set(_wmvcore_64 "${_build_dir}/dlls/wmvcore/x86_64-windows/wmvcore.dll")

if(EXISTS "${_winedmo_so}")
    if("${_media_lib}" IS_NEWER_THAN "${_winedmo_so}" OR "${_ffmpeg_lib}" IS_NEWER_THAN "${_winedmo_so}")
        file(REMOVE "${_winedmo_so}")
    endif()
endif()
if(EXISTS "${_wmvcore_32}" AND "${_wmq_32}" IS_NEWER_THAN "${_wmvcore_32}")
    file(REMOVE "${_wmvcore_32}")
endif()
if(EXISTS "${_wmvcore_64}" AND "${_wmq_64}" IS_NEWER_THAN "${_wmvcore_64}")
    file(REMOVE "${_wmvcore_64}")
endif()

message(STATUS "=== Building Wine (x86_64) with ${BUILD_JOBS} core(s) ===")
flagon_run(
    COMMAND ${_clean_env_prefix} "${_make_name}" "-j${BUILD_JOBS}"
    WORKING_DIRECTORY "${_build_dir}"
)

message(STATUS "=== Installing to ${INSTALL_DIR} ===")
file(MAKE_DIRECTORY "${INSTALL_DIR}")
set(_tmp_install   "${BUILD_ROOT_DIR}/.proton-tmpinstall")
set(_wine_stage    "${INSTALL_DIR}/.Wine-stage")
set(_version_stage "${INSTALL_DIR}/.WhiskyWineVersion.plist.stage")
file(REMOVE_RECURSE "${_tmp_install}" "${_wine_stage}" "${_version_stage}")
file(MAKE_DIRECTORY "${_tmp_install}" "${_wine_stage}")

flagon_run(
    COMMAND ${_install_env_prefix} "${_make_name}" install "DESTDIR=${_tmp_install}"
    WORKING_DIRECTORY "${_build_dir}"
)

file(GLOB_RECURSE _wine_bin_candidates LIST_DIRECTORIES false "${_tmp_install}/wine")
list(FILTER _wine_bin_candidates INCLUDE REGEX "/bin/wine$")
if(NOT _wine_bin_candidates)
    message(FATAL_ERROR "Could not locate installed wine binary under ${_tmp_install}")
endif()
list(GET _wine_bin_candidates 0 _wine_install_bin)
get_filename_component(_wine_bin_dir "${_wine_install_bin}" DIRECTORY)
get_filename_component(_wine_install_root "${_wine_bin_dir}" DIRECTORY)

# Trim development files and strip PE debug sections.
file(GLOB_RECURSE _wine_static_libs "${_wine_install_root}/lib/wine/*.a")
if(_wine_static_libs)
    file(REMOVE ${_wine_static_libs})
endif()
file(REMOVE_RECURSE "${_wine_install_root}/share/man")

if(STRIP_ARTIFACTS)
    message(STATUS "=== Stripping PE debug info ===")
    set(_mingw_strip "${LLVM_MINGW_BIN}/llvm-strip")
    file(GLOB_RECURSE _pe_files
        "${_wine_install_root}/lib/wine/*.dll"
        "${_wine_install_root}/lib/wine/*.exe"
        "${_wine_install_root}/lib/wine/*.sys"
        "${_wine_install_root}/lib/wine/*.cpl"
        "${_wine_install_root}/lib/wine/*.ocx"
        "${_wine_install_root}/lib/wine/*.acm"
        "${_wine_install_root}/lib/wine/*.drv"
        "${_wine_install_root}/lib/wine/*.ax"
        "${_wine_install_root}/lib/wine/*.com"
    )
    list(LENGTH _pe_files _pe_total)
    set(_pe_idx 0)
    while(_pe_idx LESS _pe_total)
        math(EXPR _pe_rem "${_pe_total} - ${_pe_idx}")
        if(_pe_rem GREATER 200)
            set(_pe_chunk 200)
        else()
            set(_pe_chunk ${_pe_rem})
        endif()
        list(SUBLIST _pe_files ${_pe_idx} ${_pe_chunk} _pe_batch)
        flagon_run(COMMAND "${_mingw_strip}" --strip-unneeded ${_pe_batch})
        math(EXPR _pe_idx "${_pe_idx} + ${_pe_chunk}")
    endwhile()
endif()

file(COPY
    "${_wine_install_root}/bin"
    "${_wine_install_root}/lib"
    "${_wine_install_root}/share"
    DESTINATION "${_wine_stage}"
)
file(REMOVE_RECURSE "${_tmp_install}")

# Restore DXVK's D3D8/9 DLLs after Wine installs its builtins.
set(_dxvk_src_dir "${VENDOR_DIR}/dxvk")
if(EXISTS "${_dxvk_src_dir}/build.w64/src/d3d9/d3d9.dll")
    message(STATUS "=== Restoring DXVK builtins over wined3d (proton install clobbered them) ===")
    foreach(_dxvk_pair "build.w64:x86_64-windows" "build.w32:i386-windows")
        string(REPLACE ":" ";" _pair_list "${_dxvk_pair}")
        list(GET _pair_list 0 _dxvk_bdir)
        list(GET _pair_list 1 _dxvk_arch)
        foreach(_dxvk_dll d3d9/d3d9.dll d3d8/d3d8.dll)
            set(_dxvk_src "${_dxvk_src_dir}/${_dxvk_bdir}/src/${_dxvk_dll}")
            if(EXISTS "${_dxvk_src}")
                get_filename_component(_dxvk_leaf "${_dxvk_dll}" NAME)
                set(_dxvk_dst "${_wine_stage}/lib/wine/${_dxvk_arch}/${_dxvk_leaf}")
                file(COPY_FILE "${_dxvk_src}" "${_dxvk_dst}")
                flagon_mark_wine_builtin("${_dxvk_dst}")
            endif()
        endforeach()
    endforeach()
    message(STATUS "DXVK restored: d3d9/d3d8 (x86_64 + i386)")
endif()

# Restore the Mullion builtins after Wine installs its Direct3D DLLs.
set(_mullion_stage "${VENDOR_DIR}/mullion-install-x86_64")
if(FLAGON_IS_MACOS AND
   IS_DIRECTORY "${_mullion_stage}/x86_64-windows" AND
   IS_DIRECTORY "${_mullion_stage}/x86_64-unix")
    message(STATUS "=== Restoring Mullion builtins over Wine's Direct3D implementation ===")
    file(GLOB _mullion_dlls "${_mullion_stage}/x86_64-windows/*.dll")
    foreach(_mdll IN LISTS _mullion_dlls)
        get_filename_component(_mleaf "${_mdll}" NAME)
        file(COPY_FILE "${_mdll}" "${_wine_stage}/lib/wine/x86_64-windows/${_mleaf}")
    endforeach()
    if(EXISTS "${_mullion_stage}/x86_64-unix/winemetal.so")
        file(COPY_FILE "${_mullion_stage}/x86_64-unix/winemetal.so"
                       "${_wine_stage}/lib/wine/x86_64-unix/winemetal.so")
    endif()
endif()

# Preserve versioned dylib symlinks when bundling remaining x86-deps runtime dylibs (Vulkan loader).
if(FLAGON_IS_MACOS)
    message(STATUS "=== Bundling runtime dylibs ===")
    file(GLOB _x86_dylibs "${X86_DEPS}/lib/*.dylib")
    if(_x86_dylibs)
        file(COPY ${_x86_dylibs} DESTINATION "${_wine_stage}/lib")
    endif()

    file(GLOB _stage_dylibs "${_wine_stage}/lib/*.dylib")
    foreach(_f IN LISTS _stage_dylibs)
        if(NOT EXISTS "${_f}" OR IS_SYMLINK "${_f}")
            continue()
        endif()
        flagon_has_bundled_ref("${_f}" _has_ref)
        if(_has_ref)
            execute_process(
                COMMAND /usr/bin/install_name_tool -add_rpath "@loader_path" "${_f}"
                OUTPUT_QUIET ERROR_QUIET
            )
            flagon_relocate_to_rpath("${_f}")
        endif()
    endforeach()
endif()

# Assert GStreamer / GLib / winegstreamer are completely absent from the staged runtime.
file(GLOB_RECURSE _gst_leaks
    "${_wine_stage}/*winegstreamer*"
    "${_wine_stage}/*libgst*"
    "${_wine_stage}/*libglib*"
    "${_wine_stage}/*libgio*"
)
if(_gst_leaks)
    message(FATAL_ERROR "Unexpected GStreamer/GLib artifacts found in ${_wine_stage}: ${_gst_leaks}")
endif()

# Install the Khronos loader under both names winevulkan can request so either resolves KosmicKrisp.
set(_kk_dylib "${VENDOR_DIR}/kosmickrisp/libvulkan_kosmickrisp.dylib")
if(FLAGON_IS_MACOS AND EXISTS "${_kk_dylib}")
    message(STATUS "=== Asserting KosmicKrisp Vulkan loader swap ===")
    file(GLOB _vk_versioned "${_wine_stage}/lib/libvulkan.1.*.dylib")
    file(REMOVE
        "${_wine_stage}/lib/libMoltenVK.dylib.mvk-stock"
        "${_wine_stage}/lib/libMoltenVK.dylib.orig"
        ${_vk_versioned}
    )
    file(REAL_PATH "${X86_DEPS}/lib/libvulkan.1.dylib" _vk_loader_real)
    file(REMOVE "${_wine_stage}/lib/libMoltenVK.dylib" "${_wine_stage}/lib/libvulkan.1.dylib")
    file(COPY_FILE "${_vk_loader_real}" "${_wine_stage}/lib/libvulkan.1.dylib")
    flagon_relocate_to_rpath("${_wine_stage}/lib/libvulkan.1.dylib")
    file(CREATE_LINK "libvulkan.1.dylib" "${_wine_stage}/lib/libMoltenVK.dylib" SYMBOLIC)

    set(_icd_dir "$ENV{HOME}/.local/share/vulkan/icd.d")
    file(MAKE_DIRECTORY "${_icd_dir}")
    file(COPY_FILE "${VENDOR_DIR}/kosmickrisp/kosmickrisp_icd.x86_64.json"
                   "${_icd_dir}/kosmickrisp_icd.x86_64.json")
    message(STATUS "KosmicKrisp loader installed as libvulkan.1.dylib (+ libMoltenVK.dylib symlink)")
endif()

# Patch rpaths on Wine x86_64-unix .so modules so dyld finds bundled dylibs in Wine/lib/.
if(FLAGON_IS_MACOS)
    message(STATUS "=== Patching rpaths on Wine unix modules ===")
    file(GLOB _unix_sos "${_wine_stage}/lib/wine/x86_64-unix/*.so")
    foreach(_so IN LISTS _unix_sos)
        execute_process(
            COMMAND /usr/bin/install_name_tool -add_rpath "@loader_path/../.." "${_so}"
            OUTPUT_QUIET ERROR_QUIET
        )
        flagon_relocate_to_rpath("${_so}")
    endforeach()
endif()

# Patch wine.inf so wineboot writes Graphics=mac explicitly into HKLM.
if(FLAGON_IS_MACOS)
    message(STATUS "=== Patching wine.inf to set Graphics driver = mac ===")
    set(_wine_inf "${_wine_stage}/share/wine/wine.inf")
    if(EXISTS "${_wine_inf}")
        file(READ "${_wine_inf}" _inf_txt)
        if(NOT _inf_txt MATCHES "(^|\n)\\[Drivers\\]")
            string(REPLACE "\\" "__FLAGON_BSLASH__" _inf_safe "${_inf_txt}")
            string(REPLACE ";" "__FLAGON_SEMI__" _inf_safe "${_inf_safe}")
            string(REPLACE "\n" ";" _inf_lines "${_inf_safe}")
            set(_out_lines "")
            set(_in_base FALSE)
            foreach(_line IN LISTS _inf_lines)
                if(_line MATCHES "^\\[BaseInstall\\]")
                    set(_in_base TRUE)
                elseif(_line MATCHES "^\\[")
                    set(_in_base FALSE)
                endif()
                list(APPEND _out_lines "${_line}")
                if(_in_base AND _line MATCHES "^AddReg=__FLAGON_BSLASH__\r?$")
                    list(APPEND _out_lines "    Drivers,__FLAGON_BSLASH__")
                endif()
            endforeach()
            list(JOIN _out_lines "\n" _inf_new)
            string(REPLACE "__FLAGON_SEMI__" ";" _inf_new "${_inf_new}")
            string(REPLACE "__FLAGON_BSLASH__" "\\" _inf_new "${_inf_new}")
            string(APPEND _inf_new "\n[Drivers]\nHKLM,Software\\Wine\\Drivers,Graphics,,\"mac\"\n")
            file(WRITE "${_wine_inf}" "${_inf_new}")
        endif()
    endif()
endif()

# Build wineserver as native arm64 using Homebrew Clang 23.
if(FLAGON_IS_MACOS)
    message(STATUS "=== Building native arm64 wineserver (Clang 23) ===")
    set(_ws_obj "${_wine_src}/build/server-arm64")
    file(REMOVE_RECURSE "${_ws_obj}")
    file(MAKE_DIRECTORY "${_ws_obj}")
    set(_ws_cc      "${CLANG23_BIN}/clang23-macos-arm64")
    separate_arguments(_ws_opt_list UNIX_COMMAND "${WINE_UNIX_OPT_FLAGS}")
    set(_ws_cflags  -std=gnu23 ${_ws_opt_list} -flto=thin -ftrivial-auto-var-init=zero)
    set(_ws_ldflags -flto=thin -Wl,-dead_strip)
    set(_ws_prefix  "")
    if(USE_CCACHE)
        set(_ws_prefix ccache)
    endif()
    file(GLOB _ws_srcs "${_wine_src}/server/*.c")
    list(SORT _ws_srcs)
    set(_ws_objs "")
    foreach(_f IN LISTS _ws_srcs)
        get_filename_component(_base "${_f}" NAME_WE)
        set(_obj "${_ws_obj}/${_base}.o")
        flagon_run(
            COMMAND ${_ws_prefix} "${_ws_cc}" ${_ws_cflags} -c -o "${_obj}" "${_f}"
                "-I${_wine_src}/build/server"
                "-I${_wine_src}/server"
                "-I${_wine_src}/build/include"
                "-I${_wine_src}/include"
                -D__WINESRC__ -DWINE_UNIX_LIB
                "-DBINDIR=\"/usr/local/bin\""
                "-DDATADIR=\"/usr/local/share\""
                -fvisibility=hidden -fno-stack-protector -fno-strict-aliasing
        )
        list(APPEND _ws_objs "${_obj}")
    endforeach()
    flagon_run(COMMAND "${_ws_cc}" ${_ws_ldflags} -o "${_wine_stage}/bin/wineserver" ${_ws_objs})
    file(REMOVE_RECURSE "${_ws_obj}")
endif()

# Remove Wine SDK/build-time tools not used at runtime.
foreach(_sdk_tool widl winebuild winecpp winedump wineg++ winegcc winemaker wmc wrc function_grep.pl)
    file(REMOVE "${_wine_stage}/bin/${_sdk_tool}")
endforeach()

# Create wine64 symlink for Whisky/Flagon compatibility.
if(NOT EXISTS "${_wine_stage}/bin/wine64")
    file(CREATE_LINK "wine" "${_wine_stage}/bin/wine64" SYMBOLIC)
endif()

# Install standalone C++26 x87-to-SSE2 runtime accelerator DLL (i386, built by CMake above).
file(COPY_FILE
    "${_cmake_build_dir}/runtime/x87-jit/whisky_x87jit.dll"
    "${_wine_stage}/lib/wine/i386-windows/whisky_x87jit.dll"
)

# Create minimal Game.app bundle around the Wine loader for macOS Game Mode and sign.
if(FLAGON_IS_MACOS)
    message(STATUS "=== Creating Game.app bundle for macOS Game Mode ===")
    set(_game_app "${_wine_stage}/Game.app")
    file(MAKE_DIRECTORY "${_game_app}/Contents/MacOS")
    file(COPY_FILE "${_wine_stage}/lib/wine/x86_64-unix/wine" "${_game_app}/Contents/MacOS/wine")
    file(WRITE "${_game_app}/Contents/Info.plist" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
\t<key>CFBundleDevelopmentRegion</key>
\t<string>en</string>
\t<key>CFBundleExecutable</key>
\t<string>wine</string>
\t<key>CFBundleIdentifier</key>
\t<string>dev.cyyever.Flagon.wine-game</string>
\t<key>CFBundleInfoDictionaryVersion</key>
\t<string>6.0</string>
\t<key>CFBundleName</key>
\t<string>Flagon Game</string>
\t<key>CFBundlePackageType</key>
\t<string>APPL</string>
\t<key>CFBundleShortVersionString</key>
\t<string>1.0</string>
\t<key>CFBundleVersion</key>
\t<string>1</string>
\t<key>LSApplicationCategoryType</key>
\t<string>public.app-category.games</string>
\t<key>LSSupportsGameMode</key>
\t<true/>
\t<key>LSUIElement</key>
\t<string>1</string>
\t<key>NSPrincipalClass</key>
\t<string>WineApplication</string>
\t<key>NSHighResolutionCapable</key>
\t<true/>
</dict>
</plist>
")
    flagon_run(COMMAND "${CMAKE_COMMAND}" "-DWINE_ROOT=${_wine_stage}" -P "${CMAKE_CURRENT_LIST_DIR}/SignWine.cmake")
endif()

# Determine Wine version from VERSION file (fallback: wine64 --version).
set(_wine_ver "")
if(EXISTS "${_wine_src}/VERSION")
    file(READ "${_wine_src}/VERSION" _ver_file_txt)
    if(_ver_file_txt MATCHES "Wine version ([0-9]+\\.[0-9]+(\\.[0-9]+)?)")
        set(_wine_ver "${CMAKE_MATCH_1}")
    endif()
endif()
if("${_wine_ver}" STREQUAL "")
    execute_process(
        COMMAND "${_wine_stage}/bin/wine64" --version
        OUTPUT_VARIABLE _ver_out
        ERROR_VARIABLE _ver_err
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    string(REGEX REPLACE "^wine-([0-9]+\\.[0-9]+(\\.[0-9]+)?).*$" "\\1" _wine_ver "${_ver_out}${_ver_err}")
endif()
string(REPLACE "." ";" _ver_parts "${_wine_ver}")
list(LENGTH _ver_parts _ver_len)
set(_major "0")
set(_minor "0")
set(_patch "0")
if(_ver_len GREATER 0)
    list(GET _ver_parts 0 _major)
endif()
if(_ver_len GREATER 1)
    list(GET _ver_parts 1 _minor)
endif()
if(_ver_len GREATER 2)
    list(GET _ver_parts 2 _patch)
endif()

# Record the vendor/proton-wine submodule commit so Flagon.app can verify its Wine build.
execute_process(
    COMMAND git -C "${_wine_src}" rev-parse --short=16 HEAD
    OUTPUT_VARIABLE _patch_digest
    OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_QUIET
)

file(WRITE "${_version_stage}" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
\t<key>version</key>
\t<dict>
\t\t<key>major</key>
\t\t<integer>${_major}</integer>
\t\t<key>minor</key>
\t\t<integer>${_minor}</integer>
\t\t<key>patch</key>
\t\t<integer>${_patch}</integer>
\t\t<key>preRelease</key>
\t\t<string></string>
\t\t<key>build</key>
\t\t<string>0</string>
\t</dict>
\t<key>patchSeriesDigest</key>
\t<string>${_patch_digest}</string>
</dict>
</plist>
")

# Atomically replace only after the complete Wine tree and its metadata have been assembled.
file(REMOVE_RECURSE "${INSTALL_DIR}/Wine")
file(RENAME "${_wine_stage}" "${INSTALL_DIR}/Wine")
file(RENAME "${_version_stage}" "${INSTALL_DIR}/WhiskyWineVersion.plist")

flagon_prewarm_rosetta_aot(
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/ntdll.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/win32u.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winemac.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winevulkan.so"
    "${INSTALL_DIR}/Wine/lib/wine/x86_64-unix/winemetal.so"
    "${_kk_dylib}"
)

message(STATUS "=== Done! ===")
message(STATUS "Wine version: ${_wine_ver}")
message(STATUS "Installed to: ${INSTALL_DIR}")
execute_process(COMMAND file "${INSTALL_DIR}/Wine/bin/wine64")
execute_process(COMMAND file "${INSTALL_DIR}/Wine/bin/wineserver")
