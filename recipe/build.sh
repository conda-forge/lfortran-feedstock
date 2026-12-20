#!/bin/bash

set -ex

export CXXFLAGS="${CXXFLAGS} -D__STDC_FORMAT_MACROS -D_LIBCPP_DISABLE_AVAILABILITY"

# Install emsdk
pushd emsdk
  ./emsdk install 6.0.9
  ./emsdk activate 6.0.9
  source ./emsdk_env.sh
  # # The Node version below must be adjusted according to emsdk version
  # rm ./node/16.20.0_64bit/bin/node
  # ln -s $(which node) ./node/16.20.0_64bit/bin/node
  export EMSDK_PATH=${EMSDK}
popd

export EMSDK_PYTHON=$BUILD_PREFIX/bin/python

if [[ "${CONDA_BUILD_CROSS_COMPILATION:-0}" == 1 ]]; then
  WRT=no
  (
    export CC=${CC_FOR_BUILD}
    export CXX=${CXX_FOR_BUILD}
    export NM=$($CC_FOR_BUILD -print-prog-name=nm)
    export AR=$($CC_FOR_BUILD -print-prog-name=ar)
    export OBJCOPY=$($CC_FOR_BUILD -print-prog-name=objcopy)
    export STRIP=$($CC_FOR_BUILD -print-prog-name=strip)
    export LFORTRAN_CC=${CC}

    # CFLAGS and CXXFLAGS are intentionally empty
    unset CFLAGS
    unset CXXFLAGS
    unset CPPFLAGS

    export LDFLAGS=${LDFLAGS//$PREFIX/$BUILD_PREFIX}
    unset LFORTRAN_COMPILER_RT_DIR

    # CMake searches $CONDA_PREFIX for LLD before CMAKE_PREFIX_PATH.
    # conda-build activates the host prefix, which holds the target-arch
    # LLD. The native compiler must link the build-platform LLD.
    export CONDA_PREFIX=$BUILD_PREFIX

    mkdir build-native
    cd build-native

    # Override cross-compilation find-root settings so the native build
    # searches BUILD_PREFIX (build-machine arch) instead of $PREFIX
    # (target/host architecture). Without this, find_library picks up
    # target-arch libraries from the host prefix and the linker reports
    # "file in wrong format".
    cmake ${CMAKE_ARGS} \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_CXX_FLAGS_RELEASE="-Wall -Wextra -O3 -funroll-loops -DNDEBUG" \
        -DCMAKE_INSTALL_PREFIX=$BUILD_PREFIX \
        -DCMAKE_PREFIX_PATH=$BUILD_PREFIX \
        -DCMAKE_FIND_ROOT_PATH=$BUILD_PREFIX \
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH \
        -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH \
        -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
        -DWITH_LLVM=yes \
        -DWITH_LLVM_STACKTRACE=no \
        -DWITH_LIBUNWIND=no \
        -DWITH_LSP=yes \
        -DWITH_XEUS=yes \
        -DWITH_RUNTIME_LIBRARY=yes \
        -DWITH_RUNTIME_STACKTRACE=yes \
        -DWITH_TARGET_WASM=yes \
        -DCMAKE_INSTALL_LIBDIR=share/lfortran/lib \
        $SRC_DIR
    make
  )
else
  WRT=yes
fi

mkdir build
cd build
export LFORTRAN_CC=${CC}
LINUX_STATIC_ARGS=""
if [[ "${target_platform:-}" == linux-* ]]; then
  LFORTRAN_COMPILER_RT_DIR="$(echo "${BUILD_PREFIX}"/lib/clang/*/lib/linux)"
  if [[ ! -d "${LFORTRAN_COMPILER_RT_DIR}" ]]; then
    echo "error: compiler-rt directory not found under ${BUILD_PREFIX}/lib/clang/*/lib/linux" >&2
    exit 1
  fi
  export LFORTRAN_COMPILER_RT_DIR

  # Build static libsodium.a and libuuid.a into a build-only prefix so they are
  # linked statically into lfortran and never shipped in $PREFIX.
  STATIC_DEPS="${SRC_DIR}/_static_deps"
  mkdir -p "${STATIC_DEPS}"
  pushd "${SRC_DIR}/thirdparty/libsodium"
    ./configure --prefix="${STATIC_DEPS}" --enable-static --disable-shared --with-pic --host="${HOST}"
    make -j"${CPU_COUNT}"
    make install
  popd
  pushd "${SRC_DIR}/thirdparty/libuuid"
    CFLAGS="${CFLAGS} -D_GNU_SOURCE -Wno-implicit-function-declaration" ./configure --prefix="${STATIC_DEPS}" --enable-static --disable-shared --with-pic --host="${HOST}"
    make -j"${CPU_COUNT}"
    make install
  popd

  LINUX_STATIC_ARGS="-DUSE_DYNAMIC_XEUS=no -DLFORTRAN_STATIC_LIBSTDCXX=yes -DWITH_LIBUNWIND=no -DCMAKE_FIND_ROOT_PATH=${STATIC_DEPS};${PREFIX};${BUILD_PREFIX}/${HOST}/sysroot"
fi
cmake ${CMAKE_ARGS} \
    ${LINUX_STATIC_ARGS} \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS_RELEASE="-Wall -Wextra -O3 -funroll-loops -DNDEBUG" \
    -DCMAKE_INSTALL_PREFIX=$PREFIX \
    -DCMAKE_PREFIX_PATH="${STATIC_DEPS:+${STATIC_DEPS};}${PREFIX}" \
    -DWITH_LLVM=yes \
    -DWITH_LLVM_STACKTRACE=no \
    -DWITH_LSP=yes \
    -DWITH_XEUS=yes \
    -DWITH_RUNTIME_LIBRARY=$WRT \
    -DWITH_RUNTIME_STACKTRACE=yes \
    -DWITH_TARGET_WASM=yes \
    -DCMAKE_INSTALL_LIBDIR=share/lfortran/lib \
    $SRC_DIR

echo "FIND CONFIG FILE"
find . -iname "*config.h"

make -j${CPU_COUNT}
make install
if [[ "${CONDA_BUILD_CROSS_COMPILATION:-0}" == 1 ]]; then
    cp ../build-native/src/runtime/*.mod $PREFIX/share/lfortran/lib/
else
    # Build Caffeine + GASNet-EX (single-node smp conduit) using Caffeine's own
    # install.sh, installed separately from liblfortran_runtime under
    # $PREFIX/share/lfortran/caffeine so users can either use it automatically
    # with `lfortran --coarray` or override it on HPC clusters.
    pushd "${SRC_DIR}/thirdparty/caffeine"
      unset CPPFLAGS FFLAGS
      # Clear conda-forge's build-time LDFLAGS so GASNet/Caffeine don't embed
      # build-prefix rpaths; use the freshly installed lfortran as FC.
      # On Linux use clang (matching ci/test_caffeine.sh) so GASNet does not
      # inject GCC-only --param flags into GASNET_LDFLAGS.
      CAFFEINE_CC="${CC}"
      CAFFEINE_CFLAGS="-fPIC "
      if [[ "${target_platform:-}" == linux-* ]]; then
        CAFFEINE_CC="${BUILD_PREFIX}/bin/clang"
        CAFFEINE_CFLAGS="--target=${HOST} --gcc-toolchain=${BUILD_PREFIX} --sysroot=${BUILD_PREFIX}/${HOST}/sysroot -fPIC "
      fi
      FC="${PREFIX}/bin/lfortran" \
      CC="${CAFFEINE_CC}" \
      CFLAGS="${CAFFEINE_CFLAGS}" \
      LDFLAGS="" \
      ./install.sh \
        --yes \
        --without-cxx \
        --prefix="${PREFIX}/share/lfortran/caffeine" \
        --verbose \
        --enable-rpath
    popd
    ln -sf ../share/lfortran/caffeine/bin/gasnetrun_smp "${PREFIX}/bin/gasnetrun_smp"
fi
