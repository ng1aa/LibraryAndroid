#!/bin/bash -e

WORK_PATH=$(cd "$(dirname "$0")"; pwd)

ANDROID_TARGET_API=${1:-24}
ANDROID_TARGET_ABI=${2:-arm64-v8a}
OPENSSL_VERSION=${3:-3.5.9}
CURL_VERSION=${4:-8.24.0}
ANDROID_NDK_VERSION=${5:-r30}

ANDROID_NDK_PATH=${WORK_PATH}/android-ndk-${ANDROID_NDK_VERSION}
OPENSSL_SRC=${WORK_PATH}/openssl-${OPENSSL_VERSION}
CURL_SRC=${WORK_PATH}/curl-${CURL_VERSION}

OPENSSL_OUT=${WORK_PATH}/out_openssl
CURL_OUT=${WORK_PATH}/out_curl
PACKAGE_DIR=${WORK_PATH}/Network

TOOLCHAIN=${ANDROID_NDK_PATH}/toolchains/llvm/prebuilt/linux-x86_64
export PATH=${TOOLCHAIN}/bin:$PATH

if [ "${ANDROID_TARGET_ABI}" != "arm64-v8a" ]; then
    echo "Chỉ hỗ trợ arm64-v8a!"
    exit 1
fi

# ---------------------------------------------------------
# 1. BUILD OPENSSL (STATIC, NO-ASM, -Os)
# ---------------------------------------------------------
echo "=== Building OpenSSL ${OPENSSL_VERSION} ==="
mkdir -p ${OPENSSL_OUT}
cd ${OPENSSL_SRC}

export ANDROID_NDK_ROOT=${ANDROID_NDK_PATH}
export CXXFLAGS="-fPIC -Os"
export CPPFLAGS="-DANDROID -fPIC -Os"

./Configure android-arm64 \
    -D__ANDROID_API__=${ANDROID_TARGET_API} \
    -static \
    no-apps no-asm no-docs no-engine no-gost no-legacy no-shared no-ssl no-tests no-zlib \
    --prefix=${OPENSSL_OUT}

make -j$(nproc)
make install_sw

# ---------------------------------------------------------
# 2. BUILD CURL (STATIC + OPENSSL BACKEND, HTTP/HTTPS ONLY)
# ---------------------------------------------------------
echo "=== Building cURL ${CURL_VERSION} ==="
mkdir -p ${CURL_OUT}
cd ${CURL_SRC}

# Ngăn pkg-config nhận nhầm thư viện x86_64 của máy chủ Ubuntu
export PKG_CONFIG_LIBDIR=""
export CC=aarch64-linux-android${ANDROID_TARGET_API}-clang
export CXX=aarch64-linux-android${ANDROID_TARGET_API}-clang++
export AR=llvm-ar
export AS=llvm-as
export LD=ld.lld
export RANLIB=llvm-ranlib
export STRIP=llvm-strip

./configure \
    --host=aarch64-linux-android \
    --prefix=${CURL_OUT} \
    --disable-shared \
    --enable-static \
    --with-openssl=${OPENSSL_OUT} \
    --with-zlib \
    --disable-ldap \
    --disable-ldaps \
    --disable-rtsp \
    --disable-dict \
    --disable-telnet \
    --disable-tftp \
    --disable-pop3 \
    --disable-imap \
    --disable-smb \
    --disable-smtp \
    --disable-gopher \
    --disable-mqtt \
    --disable-manual \
    --disable-docs \
    --without-libpsl \
    --without-libidn2 \
    --without-libssh2 \
    --without-brotli \
    --without-zstd \
    --without-nghttp2 \
    --without-librtmp \
    CPPFLAGS="-I${OPENSSL_OUT}/include -DANDROID -fPIC -Os" \
    CFLAGS="-fPIC -Os" \
    LDFLAGS="-L${OPENSSL_OUT}/lib" \
    LIBS="-ldl -lz"

make -j$(nproc)
make install

# ---------------------------------------------------------
# 3. ĐÓNG GÓI ĐÚNG CẤU TRÚC THƯ MỤC EP11Hook (ANDROID_ABI=Lib)
# ---------------------------------------------------------
mkdir -p ${PACKAGE_DIR}/openssl/Lib/lib ${PACKAGE_DIR}/curl/Lib/lib

cp -r ${OPENSSL_OUT}/include ${PACKAGE_DIR}/openssl/Lib/
cp ${OPENSSL_OUT}/lib/libssl.a ${PACKAGE_DIR}/openssl/Lib/lib/
cp ${OPENSSL_OUT}/lib/libcrypto.a ${PACKAGE_DIR}/openssl/Lib/lib/

cp -r ${CURL_OUT}/include ${PACKAGE_DIR}/curl/Lib/
cp ${CURL_OUT}/lib/libcurl.a ${PACKAGE_DIR}/curl/Lib/lib/

echo "Done! Output ready in ${PACKAGE_DIR}"