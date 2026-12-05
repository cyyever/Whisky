# Cross-build LLVM 23 static libraries for Mullion's x86_64 Wine bridge
# from the vendor/llvm-project submodule (cyyever/llvm-project, branch flagon).

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_require_clang23_wrappers()

set(_src    "${VENDOR_DIR}/llvm-project")
set(_build  "${VENDOR_DIR}/llvm23-build-x86_64")
set(_prefix "${VENDOR_DIR}/llvm23-x86_64")

if(NOT EXISTS "${_src}/llvm/CMakeLists.txt")
    message(FATAL_ERROR "LLVM source missing at ${_src}; run 'git submodule update --init vendor/llvm-project'.")
endif()
flagon_check_submodule_pin("vendor/llvm-project" "LLVM")

set(ENV{CCACHE_DISABLE} "1")
message(STATUS "Configuring LLVM 23 for x86_64 macOS (Clang 23, C++26, ${BUILD_TYPE})")
flagon_run(
    COMMAND "${CMAKE_COMMAND}"
        -S "${_src}/llvm"
        -B "${_build}"
        -G Ninja
        "-DCMAKE_BUILD_TYPE=${CMAKE_SUB_BUILD_TYPE}"
        "-DCMAKE_C_COMPILER=${CLANG23_BIN}/clang23-macos-x86_64"
        "-DCMAKE_CXX_COMPILER=${CLANG23_BIN}/clangxx23-macos-x86_64"
        -DCMAKE_CXX_STANDARD=26
        -DCMAKE_C_VISIBILITY_PRESET=hidden
        -DCMAKE_CXX_VISIBILITY_PRESET=hidden
        -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
        "-DCMAKE_INSTALL_PREFIX=${_prefix}"
        -DCMAKE_OSX_ARCHITECTURES=x86_64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
        "-DCMAKE_C_FLAGS=${X86_64_ARCH_FLAGS}"
        "-DCMAKE_CXX_FLAGS=${X86_64_ARCH_FLAGS}"
        -DLLVM_HOST_TRIPLE=x86_64-apple-darwin
        -DLLVM_DEFAULT_TARGET_TRIPLE=x86_64-apple-darwin
        -DLLVM_TARGETS_TO_BUILD=
        -DLLVM_ENABLE_PROJECTS=
        "-DLLVM_ENABLE_ASSERTIONS=${LLVM_ASSERTIONS}"
        -DLLVM_ENABLE_RTTI=OFF
        -DLLVM_ENABLE_ZLIB=OFF
        -DLLVM_ENABLE_ZSTD=OFF
        -DLLVM_ENABLE_LIBXML2=OFF
        -DLLVM_ENABLE_TERMINFO=OFF
        -DLLVM_ENABLE_LIBEDIT=OFF
        -DLLVM_ENABLE_CURSES=OFF
        -DLLVM_ENABLE_CURL=OFF
        -DLLVM_ENABLE_HTTPLIB=OFF
        -DLLVM_ENABLE_FFI=OFF
        -DLLVM_ENABLE_DIA_SDK=OFF
        -DLLVM_ENABLE_LIBPFM=OFF
        -DLLVM_ENABLE_Z3_SOLVER=OFF
        -DLLVM_ENABLE_TELEMETRY=OFF
        -DLLVM_ENABLE_BACKTRACES=OFF
        -DLLVM_ENABLE_CRASH_OVERRIDES=OFF
        -DLLVM_ENABLE_OCAMLDOC=OFF
        -DLLVM_ENABLE_BINDINGS=OFF
        -DLLVM_ENABLE_PLUGINS=OFF
        -DLLVM_BUILD_LLVM_DYLIB=OFF
        -DLLVM_LINK_LLVM_DYLIB=OFF
        -DLLVM_BUILD_TOOLS=OFF
        -DLLVM_INCLUDE_TESTS=OFF
        -DLLVM_BUILD_TESTS=OFF
        -DLLVM_INCLUDE_BENCHMARKS=OFF
        -DLLVM_INCLUDE_EXAMPLES=OFF
        -DLLVM_BUILD_EXAMPLES=OFF
        -DLLVM_INCLUDE_DOCS=OFF
        -DLLVM_BUILD_DOCS=OFF
        -DLLVM_INCLUDE_UTILS=OFF
        -DLLVM_BUILD_UTILS=OFF
        -DLLVM_OPTIMIZED_TABLEGEN=ON
)

# Build and install ONLY the 52 LLVM static libraries linked by Mullion's airconv
# (`llvm-config --libs bitwriter passes`), skipping all unrelated LLVM subsystems
# (OrcJIT, MCJIT, LTO, FileCheck, DWARFLinker, MCA, XRay, TableGen, FuzzMutate, etc.).
set(_mullion_llvm_libs
    LLVMPasses LLVMIRPrinter LLVMHipStdPar LLVMCoroutines LLVMipo
    LLVMInstrumentation LLVMVectorize LLVMSandboxIR LLVMLinker LLVMFrontendOpenMP
    LLVMFrontendDirective LLVMFrontendAtomic LLVMFrontendOffloading LLVMObjectYAML
    LLVMGlobalISel LLVMSelectionDAG LLVMCodeGen LLVMTarget LLVMScalarOpts
    LLVMInstCombine LLVMObjCARCOpts LLVMCodeGenTypes LLVMCGData LLVMCFGuard
    LLVMAggressiveInstCombine LLVMTransformUtils LLVMBitWriter LLVMAnalysis
    LLVMProfileData LLVMSymbolize LLVMDebugInfoBTF LLVMDebugInfoPDB
    LLVMDebugInfoMSF LLVMDebugInfoCodeView LLVMDebugInfoGSYM LLVMDebugInfoDWARF
    LLVMObject LLVMTextAPI LLVMMCParser LLVMIRReader LLVMAsmParser LLVMMC
    LLVMDebugInfoDWARFLowLevel LLVMBitReader LLVMFrontendHLSL LLVMCore LLVMRemarks
    LLVMBitstreamReader LLVMBinaryFormat LLVMTargetParser LLVMSupport LLVMDemangle
)
set(_install_targets install-llvm-headers install-llvm-config)
foreach(_lib IN LISTS _mullion_llvm_libs)
    list(APPEND _install_targets "install-${_lib}")
endforeach()

message(STATUS "Building Mullion-required LLVM 23 static libraries (52 libs) with ${BUILD_JOBS} job(s)")
file(REMOVE_RECURSE "${_prefix}")
flagon_run(
    COMMAND ninja -C "${_build}" -j "${BUILD_JOBS}" ${_install_targets}
)

execute_process(COMMAND "${_prefix}/bin/llvm-config" --version OUTPUT_VARIABLE _actual_ver OUTPUT_STRIP_TRAILING_WHITESPACE)
execute_process(COMMAND "${_prefix}/bin/llvm-config" --host-target OUTPUT_VARIABLE _actual_tgt OUTPUT_STRIP_TRAILING_WHITESPACE)
execute_process(COMMAND "${_prefix}/bin/llvm-config" --assertion-mode OUTPUT_VARIABLE _asserts OUTPUT_STRIP_TRAILING_WHITESPACE)
if(NOT _actual_ver MATCHES "^23\\." OR NOT _actual_tgt MATCHES "^x86_64-" OR NOT "${_asserts}" STREQUAL "${LLVM_ASSERTIONS}")
    message(FATAL_ERROR "LLVM verification failed: version=${_actual_ver} target=${_actual_tgt} assertions=${_asserts}")
endif()

file(REMOVE_RECURSE "${_build}")
file(TOUCH "${_prefix}/.built")
message(STATUS "LLVM ${_actual_ver} installed for ${_actual_tgt} at ${_prefix}")
