#!/bin/bash -e

WORK_PATH=$(cd "$(dirname "$0")"; pwd)

ANDROID_TARGET_API=${1:-28}
ANDROID_TARGET_ABI=${2:-arm64-v8a}
CURL_VERSION=${3:-8.24.0}
OPENSSL_VERSION=${4:-4.1.1}
ANDROID_NDK_VERSION=${5:-r30}

# Tùy chọn qua env
OBF_CFLAGS="${OBF_CFLAGS:-}"
DISABLE_EXTRA_OPENSSL_ALGOS="${DISABLE_EXTRA_OPENSSL_ALGOS:-1}"
DISABLE_COOKIES="${DISABLE_COOKIES:-1}"
DISABLE_HSTS="${DISABLE_HSTS:-1}"
DISABLE_ALTSVC="${DISABLE_ALTSVC:-1}"
DISABLE_PROXY="${DISABLE_PROXY:-1}"

ANDROID_NDK_PATH=${WORK_PATH}/android-ndk-${ANDROID_NDK_VERSION}
CURL_SRC=${WORK_PATH}/curl-${CURL_VERSION}
OPENSSL_SRC=${WORK_PATH}/openssl-${OPENSSL_VERSION}

CURL_BUILD=${WORK_PATH}/build_curl_${ANDROID_TARGET_ABI}
OPENSSL_BUILD=${WORK_PATH}/build_openssl_${ANDROID_TARGET_ABI}
CURL_OUT=${WORK_PATH}/out_curl_${ANDROID_TARGET_ABI}
OPENSSL_OUT=${WORK_PATH}/out_openssl_${ANDROID_TARGET_ABI}
PACKAGE_DIR=${WORK_PATH}/Library

TOOLCHAIN=${ANDROID_NDK_PATH}/toolchains/llvm/prebuilt/linux-x86_64
export PATH=${TOOLCHAIN}/bin:$PATH

EFFECTIVE_API=${ANDROID_TARGET_API}

case "${ANDROID_TARGET_ABI}" in
    arm64-v8a)
        CURL_HOST="aarch64-linux-android"
        CLANG_PREFIX="aarch64-linux-android${EFFECTIVE_API}"
        OPENSSL_TARGET="android-arm64"
        ;;
    armeabi-v7a)
        CURL_HOST="armv7a-linux-androideabi"
        CLANG_PREFIX="armv7a-linux-androideabi${EFFECTIVE_API}"
        OPENSSL_TARGET="android-arm"
        ;;
    x86)
        CURL_HOST="i686-linux-android"
        CLANG_PREFIX="i686-linux-android${EFFECTIVE_API}"
        OPENSSL_TARGET="android-x86"
        ;;
    x86_64)
        CURL_HOST="x86_64-linux-android"
        CLANG_PREFIX="x86_64-linux-android${EFFECTIVE_API}"
        OPENSSL_TARGET="android-x86_64"
        ;;
    riscv64)
        # NDK r30 hỗ trợ riscv64 tối thiểu từ API 35
        if [ "${EFFECTIVE_API}" -lt 35 ]; then
            EFFECTIVE_API=35
        fi
        CURL_HOST="riscv64-linux-android"
        CLANG_PREFIX="riscv64-linux-android${EFFECTIVE_API}"
        OPENSSL_TARGET="android-riscv64"
        ;;
    *)
        echo "Kiến trúc không được hỗ trợ: ${ANDROID_TARGET_ABI}"
        exit 1
        ;;
esac

# Cờ chung: ẩn symbol mặc định + tách section + bỏ .comment + xóa đường dẫn runner khỏi macro/debug
COMMON_FLAGS="-fPIC -Os -fvisibility=hidden -ffunction-sections -fdata-sections -fno-ident -ffile-prefix-map=${WORK_PATH}=. -fmacro-prefix-map=${WORK_PATH}=.${OBF_CFLAGS:+ ${OBF_CFLAGS}}"

# 1. BUILD OPENSSL TRƯỚC ĐỂ CUNG CẤP HEADER & LIB CHO CURL
echo "=== Building OpenSSL ${OPENSSL_VERSION} [${ANDROID_TARGET_ABI} - API ${EFFECTIVE_API}] ==="
rm -rf "${OPENSSL_BUILD}" "${OPENSSL_OUT}"
mkdir -p "${OPENSSL_BUILD}" "${OPENSSL_OUT}"
cd "${OPENSSL_BUILD}"

export ANDROID_NDK_ROOT=${ANDROID_NDK_PATH}
export CPPFLAGS="-DANDROID"
export CFLAGS="${COMMON_FLAGS}"
export CXXFLAGS="${COMMON_FLAGS}"

OPENSSL_BASE_OPTS=(
    no-apps no-asm no-docs no-engine no-err no-filenames
    no-gost no-legacy no-shared no-ssl no-tests no-zlib
)

OPENSSL_EXTRA_OPTS=()
if [ "${DISABLE_EXTRA_OPENSSL_ALGOS}" = "1" ]; then
    CANDIDATES=(
        dso autoload-config ui-console quic
        sm2 sm3 sm4 camellia aria idea seed bf cast
        rc2 rc4 rc5 md2 md4 mdc2 rmd160 whirlpool
        srp cmp crmf ct ts scrypt
        ml-dsa ml-kem slh-dsa siphash blake2
    )
    for opt in "${CANDIDATES[@]}"; do
        if grep -Eq "['\"]${opt}['\"]" "${OPENSSL_SRC}/Configure"; then
            OPENSSL_EXTRA_OPTS+=("no-${opt}")
        fi
    done
    echo "OpenSSL extra disable opts: ${OPENSSL_EXTRA_OPTS[*]}"
fi

# Chạy Configure với --prefix=/ --libdir=lib --openssldir=/ để không nhúng LibraryAndroid vào MODULESDIR
# Nếu bộ cờ mở rộng bị xung đột trên phiên bản OpenSSL cụ thể thì fallback về bộ cờ nền an toàn
if ! perl "${OPENSSL_SRC}/Configure" "${OPENSSL_TARGET}" \
    -D__ANDROID_API__="${EFFECTIVE_API}" \
    -static \
    "${OPENSSL_BASE_OPTS[@]}" \
    "${OPENSSL_EXTRA_OPTS[@]}" \
    --prefix=/ \
    --libdir=lib \
    --openssldir=/; then
    echo "WARN: Extra OpenSSL opts failed, retrying with base opts only..."
    rm -rf "${OPENSSL_BUILD:?}"/*
    perl "${OPENSSL_SRC}/Configure" "${OPENSSL_TARGET}" \
        -D__ANDROID_API__="${EFFECTIVE_API}" \
        -static \
        "${OPENSSL_BASE_OPTS[@]}" \
        --prefix=/ \
        --libdir=lib \
        --openssldir=/
fi

# Patch OPENSSL_FUNC -> "" sau Configure để bỏ chuỗi tên hàm __func__ (ssl_*, EVP_*, ossl_*)
for hdir in "${OPENSSL_SRC}/include" "${OPENSSL_BUILD}/include"; do
    if [ -d "${hdir}" ]; then
        find "${hdir}" -type f \( -name '*.h' -o -name '*.in' \) -print0 | xargs -0 -r sed -i -E \
            's/^([[:space:]]*#[[:space:]]*define[[:space:]]+OPENSSL_FUNC[[:space:]]+)(__func__|__FUNCTION__|__PRETTY_FUNCTION__|"\(unknown function\)").*$/\1""/'
    fi
done
echo "Check OPENSSL_FUNC after patch:"
grep -rn "define[[:space:]]\+OPENSSL_FUNC" "${OPENSSL_SRC}/include" "${OPENSSL_BUILD}/include" 2>/dev/null || true

make -j"$(nproc)"
make DESTDIR="${OPENSSL_OUT}" install_sw

# 2. BUILD CURL (STATIC + OPENSSL BACKEND, HTTP/HTTPS TỐI GIẢN)
echo "=== Building cURL ${CURL_VERSION} [${ANDROID_TARGET_ABI} - API ${EFFECTIVE_API}] ==="
rm -rf "${CURL_BUILD}" "${CURL_OUT}"
mkdir -p "${CURL_BUILD}" "${CURL_OUT}"
cd "${CURL_BUILD}"

export PKG_CONFIG_LIBDIR=""
export CC=${CLANG_PREFIX}-clang
export CXX=${CLANG_PREFIX}-clang++
export AR=llvm-ar
export AS=llvm-as
export LD=ld.lld
export RANLIB=llvm-ranlib
export STRIP=llvm-strip

CURL_OPTS=(
    --host="${CURL_HOST}"
    --prefix="${CURL_OUT}"
    --disable-shared
    --enable-static
    --with-openssl="${OPENSSL_OUT}"
    --with-zlib
    --disable-debug
    --disable-curldebug
    --disable-verbose
    --disable-progress-meter
    --disable-ftp
    --disable-file
    --disable-ldap
    --disable-ldaps
    --disable-rtsp
    --disable-dict
    --disable-telnet
    --disable-tftp
    --disable-pop3
    --disable-imap
    --disable-smb
    --disable-smtp
    --disable-gopher
    --disable-mqtt
    --disable-manual
    --disable-docs
    --disable-doh
    --disable-netrc
    --disable-dnsshuffle
    --disable-ntlm
    --disable-sspi
    --disable-tls-srp
    --disable-unix-sockets
    --disable-socketpair
    --disable-ipfs
    --disable-websockets
    --disable-kerberos-auth
    --disable-negotiate-auth
    --disable-aws
    --disable-dateparse
    --without-libpsl
    --without-libidn2
    --without-libssh2
    --without-brotli
    --without-zstd
    --without-nghttp2
    --without-librtmp
)

[ "${DISABLE_COOKIES}" = "1" ] && CURL_OPTS+=(--disable-cookies)
[ "${DISABLE_HSTS}" = "1" ] && CURL_OPTS+=(--disable-hsts)
[ "${DISABLE_ALTSVC}" = "1" ] && CURL_OPTS+=(--disable-alt-svc)
[ "${DISABLE_PROXY}" = "1" ] && CURL_OPTS+=(--disable-proxy)

"${CURL_SRC}/configure" \
    "${CURL_OPTS[@]}" \
    CPPFLAGS="-I${OPENSSL_OUT}/include -DANDROID" \
    CFLAGS="${COMMON_FLAGS}" \
    LDFLAGS="-L${OPENSSL_OUT}/lib" \
    LIBS="-ldl -lz"

make -j"$(nproc)"
make install

# 3. DỌN DEBUG INFO TRÊN FILE .a (KHÔNG DÙNG --strip-all VÌ SẼ HỎNG LINK)
llvm-strip --strip-debug \
    "${CURL_OUT}/lib/libcurl.a" \
    "${OPENSSL_OUT}/lib/libssl.a" \
    "${OPENSSL_OUT}/lib/libcrypto.a"

# 4. ĐÓNG GÓI THEO TỪNG KIẾN TRÚC ABI
rm -rf "${PACKAGE_DIR}/curl/${ANDROID_TARGET_ABI}" "${PACKAGE_DIR}/openssl/${ANDROID_TARGET_ABI}"
mkdir -p "${PACKAGE_DIR}/curl/${ANDROID_TARGET_ABI}/lib" "${PACKAGE_DIR}/openssl/${ANDROID_TARGET_ABI}/lib"

cp -r "${CURL_OUT}/include" "${PACKAGE_DIR}/curl/${ANDROID_TARGET_ABI}/"
cp "${CURL_OUT}/lib/libcurl.a" "${PACKAGE_DIR}/curl/${ANDROID_TARGET_ABI}/lib/"

cp -r "${OPENSSL_OUT}/include" "${PACKAGE_DIR}/openssl/${ANDROID_TARGET_ABI}/"
cp "${OPENSSL_OUT}/lib/libssl.a" "${PACKAGE_DIR}/openssl/${ANDROID_TARGET_ABI}/lib/"
cp "${OPENSSL_OUT}/lib/libcrypto.a" "${PACKAGE_DIR}/openssl/${ANDROID_TARGET_ABI}/lib/"

rm -rf "${CURL_BUILD}" "${OPENSSL_BUILD}" "${CURL_OUT}" "${OPENSSL_OUT}"

echo "Done! Output ready in ${PACKAGE_DIR} for ${ANDROID_TARGET_ABI}"