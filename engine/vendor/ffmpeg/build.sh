#!/bin/sh
set -eu
archive=ffmpeg-8.1.4.tar.xz
cd "$(dirname "$0")"
echo "8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac  $archive" | sha256sum -c -
mkdir -p "$OUT_DIR/ffmpeg"
cd "$OUT_DIR/ffmpeg"
set --
if [ "$CARGO_CFG_TARGET_OS" = android ]; then
    case "$CARGO_CFG_TARGET_ARCH" in
        aarch64) arch=aarch64 ;;
        x86_64) arch=x86_64 ;;
        *) exit 1 ;;
    esac
    bin=$(dirname "$FF_CC")
    set -- --enable-cross-compile --extra-ldflags="$FF_FLAGS" --target-os=android --arch="$arch" \
        --ar="$bin/llvm-ar" --ranlib="$bin/llvm-ranlib" --nm="$bin/llvm-nm" --strip="$bin/llvm-strip"
fi
key=$(printf "%s\n" "$archive" "$FF_CC" "$FF_FLAGS" "$@" "$(cat "$OLDPWD/build.sh")" | sha256sum)
if [ ! -f .pereliv-config ] || [ "$(cat .pereliv-config)" != "$key" ]; then
    tar -xf "$OLDPWD/$archive" --strip-components=1
./configure --disable-everything --disable-autodetect --disable-network --disable-protocols \
    --disable-programs --disable-doc --disable-debug --disable-avdevice --disable-avfilter \
    --disable-swscale --disable-swresample --disable-asm --enable-small --enable-pic \
    --enable-demuxer=ape,asf --enable-decoder=ape,wmav1,wmav2,wmapro,wmalossless,wmavoice \
    --cc="$FF_CC" --extra-cflags="$FF_FLAGS -fvisibility=hidden" "$@"
    echo "$key" > .pereliv-config
fi
make -j"${NUM_JOBS:-1}" libavformat/libavformat.a libavcodec/libavcodec.a libavutil/libavutil.a
