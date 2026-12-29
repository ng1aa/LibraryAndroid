#!/bin/bash -e

WORK_PATH=$(cd "$(dirname "$0")"; pwd)

# Cấu hình mặc định cho OpenSSL 1.1.1l (24 Aug 2021) - chỉ build arm64-v8a (.so)
ANDROID_TARGET_API=${1:-21}
OPENSSL_VERSION=${2:-1.1.1l}
OPENSSL_TAG=${3:-OpenSSL_1_1_1l}
ANDROID_NDK_PATH=${4:-${ANDROID_NDK_PATH:-}}

# Tùy chọn qua biến môi trường để căn chỉnh gần với libtarget.so khi diff bằng Diaphora
OPT_LEVEL="${OPT_LEVEL:--O2}"            # -O2 | -O3 | -Os
DISABLE_ASM="${DISABLE_ASM:-0}"          # 0 = giữ ASM ARM64 mặc định, 1 = thêm no-asm
KEEP_DEBUG_INFO="${KEEP_DEBUG_INFO:-1}"  # 1 = giữ -g & không strip (khuyên dùng cho Diaphora/IDA)

ANDROID_TARGET_ABI="arm64-v8a"
OPENSSL_TARGET="android-arm64"

OPENSSL_SRC="${WORK_PATH}/openssl-${OPENSSL_VERSION}"
OPENSSL_BUILD="${WORK_PATH}/build_openssl_${OPENSSL_VERSION}_${ANDROID_TARGET_ABI}"
PACKAGE_DIR="${WORK_PATH}/Library/openssl/${ANDROID_TARGET_ABI}"
OUT_LIB_DIR="${PACKAGE_DIR}/lib"
OUT_INC_DIR="${PACKAGE_DIR}/include"

# 1. Tìm Android NDK nếu chưa truyền vào
if [ -z "${ANDROID_NDK_PATH}" ]; then
    for candidate in \
        "${ANDROID_NDK_LATEST_HOME:-}" \
        "${ANDROID_NDK_ROOT:-}" \
        "${ANDROID_NDK_HOME:-}" \
        "${ANDROID_NDK:-}"; do
        if [ -n "${candidate}" ] && [ -d "${candidate}" ]; then
            ANDROID_NDK_PATH="${candidate}"
            break
        fi
    done
fi

if [ -z "${ANDROID_NDK_PATH}" ] && [ -d "/usr/local/lib/android/sdk/ndk" ]; then
    ANDROID_NDK_PATH=$(ls -d /usr/local/lib/android/sdk/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)
fi

if [ -z "${ANDROID_NDK_PATH}" ] || [ ! -d "${ANDROID_NDK_PATH}" ]; then
    echo "ERROR: Không tìm thấy thư mục Android NDK! Hãy truyền đường dẫn qua tham số thứ 4 hoặc biến ANDROID_NDK_PATH."
    exit 1
fi

if [ ! -d "${OPENSSL_SRC}" ]; then
    echo "ERROR: Không tìm thấy mã nguồn OpenSSL tại: ${OPENSSL_SRC}"
    exit 1
fi

TOOLCHAIN="${ANDROID_NDK_PATH}/toolchains/llvm/prebuilt/linux-x86_64"
if [ ! -d "${TOOLCHAIN}/bin" ]; then
    echo "ERROR: Không tìm thấy LLVM toolchain tại: ${TOOLCHAIN}/bin"
    exit 1
fi

# OpenSSL 1.1.1l ưu tiên ANDROID_NDK_HOME; export cả 3 biến để tương thích nhiều bản NDK
export ANDROID_NDK_ROOT="${ANDROID_NDK_PATH}"
export ANDROID_NDK_HOME="${ANDROID_NDK_PATH}"
export ANDROID_NDK="${ANDROID_NDK_PATH}"

# Tạo shim cho các công cụ GNU binutils đã bị gỡ bỏ ở NDK r23+
SHIM_DIR="${WORK_PATH}/.ndk-shims"
rm -rf "${SHIM_DIR}"
mkdir -p "${SHIM_DIR}"
for tool in ar ranlib nm strip objdump readelf; do
    if [ ! -e "${TOOLCHAIN}/bin/aarch64-linux-android-${tool}" ] && [ -x "${TOOLCHAIN}/bin/llvm-${tool}" ]; then
        ln -sf "${TOOLCHAIN}/bin/llvm-${tool}" "${SHIM_DIR}/aarch64-linux-android-${tool}"
    fi
done

export PATH="${SHIM_DIR}:${TOOLCHAIN}/bin:${PATH}"
unset CC CXX AR AS LD RANLIB STRIP

CLANG_BIN="aarch64-linux-android${ANDROID_TARGET_API}-clang"
if ! command -v "${CLANG_BIN}" >/dev/null 2>&1; then
    echo "ERROR: Không tìm thấy compiler ${CLANG_BIN} trong ${TOOLCHAIN}/bin"
    exit 1
fi

echo "=== Building OpenSSL ${OPENSSL_VERSION} (${OPENSSL_TAG}) ==="
echo "ABI:          ${ANDROID_TARGET_ABI} (API ${ANDROID_TARGET_API})"
echo "NDK:          ${ANDROID_NDK_PATH}"
echo "OPT_LEVEL:    ${OPT_LEVEL}"
echo "DISABLE_ASM:  ${DISABLE_ASM}"
echo "DEBUG_INFO:   ${KEEP_DEBUG_INFO}"

# 2. Chuẩn bị thư mục build & output
rm -rf "${OPENSSL_BUILD}" "${PACKAGE_DIR}"
mkdir -p "${OPENSSL_BUILD}" "${OUT_LIB_DIR}" "${OUT_INC_DIR}"
cd "${OPENSSL_BUILD}"

# Giữ nguyên visibility mặc định, err, filenames và OPENSSL_FUNC
# để có đầy đủ tên hàm/symbol/debug info khi mở trong IDA Pro & Diaphora.
CONFIGURE_OPTS=(
    "${OPENSSL_TARGET}"
    shared
    "-D__ANDROID_API__=${ANDROID_TARGET_API}"
    "-fPIC"
    "${OPT_LEVEL}"
    no-tests
    no-zlib
    --prefix=/
    --libdir=lib
    --openssldir=/
)

if [ "${KEEP_DEBUG_INFO}" = "1" ]; then
    CONFIGURE_OPTS+=("-g")
fi

if [ "${DISABLE_ASM}" = "1" ]; then
    CONFIGURE_OPTS+=("no-asm")
fi

perl "${OPENSSL_SRC}/Configure" "${CONFIGURE_OPTS[@]}"

# Chỉ build thư viện (libcrypto.so, libssl.so), bỏ qua apps/openssl
make -j"$(nproc)" AR=llvm-ar RANLIB=llvm-ranlib build_libs

# 3. Copy file .so thật (giải tham chiếu symlink để mở trực tiếp trên Windows/IDA)
for name in libssl libcrypto; do
    if [ -e "${OPENSSL_BUILD}/${name}.so" ]; then
        cp -L "${OPENSSL_BUILD}/${name}.so" "${OUT_LIB_DIR}/${name}.so"
    else
        FOUND_SO=$(ls -1 "${OPENSSL_BUILD}/${name}.so."* 2>/dev/null | head -n 1 || true)
        if [ -n "${FOUND_SO}" ]; then
            cp -L "${FOUND_SO}" "${OUT_LIB_DIR}/${name}.so"
        else
            echo "ERROR: Không tìm thấy ${name}.so sau khi build!"
            exit 1
        fi
    fi
done

# Giữ cả header gốc + header sinh ra lúc Configure (opensslconf.h)
cp -r "${OPENSSL_SRC}/include/openssl" "${OUT_INC_DIR}/"
if [ -d "${OPENSSL_BUILD}/include/openssl" ]; then
    cp -r "${OPENSSL_BUILD}/include/openssl/." "${OUT_INC_DIR}/openssl/"
fi

# 4. Kiểm tra nhanh kết quả symbol & debug info
echo "=== Verify output ==="
ls -lh "${OUT_LIB_DIR}/libssl.so" "${OUT_LIB_DIR}/libcrypto.so"
for so in "${OUT_LIB_DIR}/libssl.so" "${OUT_LIB_DIR}/libcrypto.so"; do
    echo "--- ${so} ---"
    file "${so}" || true
    llvm-readelf -S "${so}" | grep -E '\.(symtab|debug_info)' || true
done

echo "--- Key SSL symbols in libssl.so ---"
llvm-nm "${OUT_LIB_DIR}/libssl.so" | grep -E ' (SSL_write|SSL_read|ssl_write_internal|SSL_do_handshake)$' || true

# Dọn thư mục tạm
cd "${WORK_PATH}"
rm -rf "${OPENSSL_BUILD}" "${SHIM_DIR}"

echo "Done! Output ready in ${PACKAGE_DIR}"
