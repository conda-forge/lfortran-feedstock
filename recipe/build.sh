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

# Private static archives for the shipped driver. conda-forge's libsodium and
# zeromq packages are shared-only, and the shared zeromq build also links
# krb5. These archives are not installed into the package.
STATIC_PREFIX="${SRC_DIR}/static-prefix"
mkdir -p "${STATIC_PREFIX}"

copy_conda_gnuconfig() {
  if [[ "${CONDA_BUILD_CROSS_COMPILATION:-0}" != 1 ]]; then
    return
  fi
  local dest
  for dest in build-aux config .; do
    if [[ -f "${dest}/config.sub" ]]; then
      cp "${BUILD_PREFIX}/share/gnuconfig/config.guess" "${dest}/config.guess"
      cp "${BUILD_PREFIX}/share/gnuconfig/config.sub" "${dest}/config.sub"
    fi
  done
}

build_static_autotools() {
  local src_dir="$1"
  shift
  pushd "${src_dir}"
  copy_conda_gnuconfig
  local cross_args=""
  if [[ "${CONDA_BUILD_CROSS_COMPILATION:-0}" == 1 ]]; then
    cross_args="--host=${HOST} --build=${BUILD}"
  fi
  # shellcheck disable=SC2086
  ./configure \
      --prefix="${STATIC_PREFIX}" \
      --libdir="${STATIC_PREFIX}/lib" \
      --disable-shared \
      --enable-static \
      ${cross_args} \
      "$@"
  make -j"${CPU_COUNT}"
  make install
  popd
}

build_static_autotools "${SRC_DIR}/static-src/libsodium"

# --with-libsodium must be exactly "yes"; a prefix makes configure ignore it.
# Point the link test at the archive so the host prefix's libsodium.so, pulled
# in by xeus-zmq, is not selected.
export sodium_CFLAGS="-I${STATIC_PREFIX}/include"
# A path to libsodium.a is absorbed into libzmq.a by libtool, which GNU ld
# then rejects. -L/-l leaves the sodium symbols undefined in libzmq.a. The
# driver links libsodium.a by full path afterwards.
export sodium_LIBS="-L${STATIC_PREFIX}/lib -lsodium"
build_static_autotools "${SRC_DIR}/static-src/zeromq" \
    --disable-Werror \
    --disable-drafts \
    --with-libsodium \
    --disable-libsodium_randombytes_close
unset sodium_CFLAGS
unset sodium_LIBS

test -f "${STATIC_PREFIX}/lib/libsodium.a"
test -f "${STATIC_PREFIX}/lib/libzmq.a"
test -f "${PREFIX}/lib/libcrypto.a"
test -f "${PREFIX}/lib/libz.a"
test -f "${PREFIX}/lib/libzstd.a"
test -f "${PREFIX}/lib/libxeus.a"
test -f "${PREFIX}/lib/libxeus-zmq.a"

STATIC_XEUS_LIBS="${STATIC_PREFIX}/lib/libzmq.a;${STATIC_PREFIX}/lib/libsodium.a;${PREFIX}/lib/libcrypto.a"
if [[ "${target_platform}" == linux-* ]]; then
  test -f "${PREFIX}/lib/libuuid.a"
  STATIC_XEUS_LIBS="${STATIC_XEUS_LIBS};${PREFIX}/lib/libuuid.a"
fi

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
cmake ${CMAKE_ARGS} \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS_RELEASE="-Wall -Wextra -O3 -funroll-loops -DNDEBUG" \
    -DCMAKE_INSTALL_PREFIX=$PREFIX \
    -DCMAKE_PREFIX_PATH=$PREFIX \
    -DWITH_LLVM=yes \
    -DWITH_LLVM_STACKTRACE=no \
    -DWITH_LIBUNWIND=no \
    -DWITH_LSP=yes \
    -DWITH_XEUS=yes \
    -DLFORTRAN_LINK_STATIC_XEUS=yes \
    -DLFORTRAN_STATIC_XEUS_LIBS="${STATIC_XEUS_LIBS}" \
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
fi
