#!/usr/bin/env bash
# Private YukiZygisk package for this 4.14 kernel.
# The file is named android13-5.10_yukizygisk.ko. That is only the label
# Viola uses. The ELF is built against the 4.14 tree in this job.
set -euo pipefail

ARCH="${KERNEL_ARCH:-arm64}"
YZ="$GITHUB_WORKSPACE/YukiZygisk"
NDK_ROOT="${RUNNER_TEMP:-/tmp}/android-ndk-r29"
KMI_NAME="android13-5.10"
KMI_ID=2

sudo apt-get update -y
sudo apt-get install -y cmake ninja-build unzip python3-pip gnupg
python3 -m pip install --user --break-system-packages 'cryptography>=46,<47'
export PATH="$HOME/.local/bin:$PATH"

if [[ ! -f "$NDK_ROOT/build/cmake/android.toolchain.cmake" ]]; then
	curl -fL --retry 3 -o "${RUNNER_TEMP:-/tmp}/ndk.zip" \
		https://dl.google.com/android/repository/android-ndk-r29-linux.zip
	echo "87e2bb7e9be5d6a1c6cdf5ec40dd4e0c6d07c30b  ${RUNNER_TEMP:-/tmp}/ndk.zip" | sha1sum -c -
	unzip -q "${RUNNER_TEMP:-/tmp}/ndk.zip" -d "${RUNNER_TEMP:-/tmp}"
fi
export ANDROID_NDK="$NDK_ROOT"

export PATH="$GITHUB_WORKSPACE/clang-custom/bin:$PATH"
rm -rf "$YZ"
git clone --depth 1 --recurse-submodules --shallow-submodules \
	https://github.com/Rouyashiki/YukiZygisk.git "$YZ"
patch -p1 --forward -d "$YZ" < /tmp/Patches/yukizygisk-4.14-module.patch

export GNUPGHOME="${RUNNER_TEMP:-/tmp}/yz-gnupg"
rm -rf "$GNUPGHOME"
mkdir -m 700 "$GNUPGHOME"
# Viola accepts only v4 ECDSA on NIST P-521, hashed with SHA-512.
printf 'digest-algo SHA512\n' > "$GNUPGHOME/gpg.conf"
gpg --batch --yes --pinentry-mode loopback --passphrase '' --gen-key <<'EOF'
%no-protection
Key-Type: ECDSA
Key-Curve: nistp521
Key-Usage: cert
Name-Real: YukiZygisk d2s
Name-Email: d2s@localhost
Expire-Date: 2y
Subkey-Type: ECDSA
Subkey-Curve: nistp521
Subkey-Usage: sign
EOF
PRIMARY="$(gpg --batch --with-colons --list-keys | awk -F: '$1=="fpr"{print $10; exit}')"
SIGNER="$(gpg --batch --with-colons --list-keys | awk -F: '$1=="fpr"{print $10}' | sed -n '2p')"
[[ "$SIGNER" =~ ^[0-9A-F]{40}$ && "$SIGNER" != "$PRIMARY" ]]

python3 "$YZ/tools/viola.py" prepare \
	--out "$YZ/build/viola" --profile dev --key "$SIGNER" \
	--homedir "$GNUPGHOME" --version-code 10001 \
	--build-config "api=31;ndk=29.0.14206865;strip=1;kmi=${KMI_NAME};kernel=4.14"

cmake -S "$YZ" -B "$YZ/build/viola-arm64" -G Ninja \
	-DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK/build/cmake/android.toolchain.cmake" \
	-DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-31 \
	-DCMAKE_BUILD_TYPE=Release -DVIOLA_BUILD_DIR="$YZ/build/viola" \
	-DYZ_BUILD_RUNTIME=OFF -DYZ_BUILD_ZYGISKD=OFF -DYZ_BUILD_YZCTL=OFF
cmake --build "$YZ/build/viola-arm64" --target viola
install -D -m 0755 "$YZ/build/viola-arm64/userspace/viola/viola" "$YZ/build/out/viola"
"$NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-all "$YZ/build/out/viola"
python3 "$YZ/tools/viola.py" loader --context "$YZ/build/viola" --image "$YZ/build/out/viola"

make -C "$GITHUB_WORKSPACE/device_kernel" -j"$(nproc)" \
	O=out ARCH="$ARCH" CC="ccache clang" \
	${CUSTOM_CMDS:-} ${EXTRA_CMDS:-} \
	VIOLA_KMI_ID="$KMI_ID" \
	M="$YZ/kernel" modules
llvm-strip -d "$YZ/kernel/yukizygisk.ko" 2>/dev/null || \
	"$NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" -d "$YZ/kernel/yukizygisk.ko"

build_abi() {
	local abi="$1"
	cmake -S "$YZ" -B "$YZ/build/$abi" -G Ninja \
		-DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK/build/cmake/android.toolchain.cmake" \
		-DANDROID_ABI="$abi" -DANDROID_PLATFORM=android-31 \
		-DCMAKE_BUILD_TYPE=Release -DVIOLA_BUILD_DIR="$YZ/build/viola"
	if [[ "$abi" == arm64-v8a ]]; then
		cmake --build "$YZ/build/$abi" --target zygiskd64 zygisk yukilinker_bootstrap yukizncore yzctl
	else
		cmake --build "$YZ/build/$abi" --target zygiskd32 zygisk yukilinker_bootstrap yukizncore
	fi
}
build_abi arm64-v8a
build_abi armeabi-v7a

STRIP="$NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"
stage_bin() {
	install -D -m 0755 "$1" "$2"
	"$STRIP" --strip-all "$2"
}
stage_lib() {
	install -D -m 0644 "$1" "$2"
	"$STRIP" --strip-all "$2"
}
stage_bin "$YZ/build/arm64-v8a/userspace/zygisk/daemon/zygiskd64" "$YZ/build/out/zygiskd64"
stage_bin "$YZ/build/armeabi-v7a/userspace/zygisk/daemon/zygiskd32" "$YZ/build/out/zygiskd32"
stage_bin "$YZ/build/arm64-v8a/userspace/yzctl/yzctl" "$YZ/build/out/yzctl"
stage_lib "$YZ/build/arm64-v8a/userspace/zygisk/core/libzygisk64.so" "$YZ/build/out/libzygisk64.so"
stage_lib "$YZ/build/arm64-v8a/userspace/zygisk/core/libyloader64.so" "$YZ/build/out/libyloader64.so"
stage_lib "$YZ/build/arm64-v8a/userspace/zygisk/core/libyukizncore64.so" "$YZ/build/out/libyukizncore64.so"
stage_lib "$YZ/build/armeabi-v7a/userspace/zygisk/core/libzygisk32.so" "$YZ/build/out/libzygisk32.so"
stage_lib "$YZ/build/armeabi-v7a/userspace/zygisk/core/libyloader32.so" "$YZ/build/out/libyloader32.so"
stage_lib "$YZ/build/armeabi-v7a/userspace/zygisk/core/libyukizncore32.so" "$YZ/build/out/libyukizncore32.so"

if ! command -v pnpm >/dev/null 2>&1; then
	echo "pnpm is missing. Set up Node.js 24 and pnpm 12.28.0 before this script." >&2
	exit 1
fi
(
	cd "$YZ/webui"
	pnpm install --frozen-lockfile
	pnpm build
)
if [[ ! -f "$YZ/build/webui/index.html" ]]; then
	echo "WebUI build did not produce $YZ/build/webui/index.html" >&2
	exit 1
fi

PKG="$YZ/build/package"
rm -rf "$PKG"
mkdir -p "$PKG/bin" "$PKG/lkm" "$PKG/lib64" "$PKG/lib"
cp -a "$YZ/module/." "$PKG/"
python3 - "$PKG/customize.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
t = p.read_text()
old = '''if ! KMI="$(yz_detect_kmi "$KERNEL_RELEASE")"; then
	ui_print "- Cannot detect GKI KMI from kernel release: $KERNEL_RELEASE"
	yz_select_kmi "$MODPATH" ||
		abort "! Cannot select KMI: no packaged LKM or volume-key input unavailable/timed out"
fi'''
new = '''if ! KMI="$(yz_detect_kmi "$KERNEL_RELEASE")"; then
	ui_print "- Cannot detect GKI KMI from kernel release: $KERNEL_RELEASE"
	KMI=android13-5.10
	ui_print "- Using packaged 4.14 module as $KMI"
fi'''
if old not in t:
    raise SystemExit('customize.sh KMI block not found')
p.write_text(t.replace(old, new, 1))
PY
cp -a "$YZ/build/webui" "$PKG/webroot"
cp "$YZ/kernel/yukizygisk.ko" "$PKG/lkm/${KMI_NAME}_yukizygisk.ko"
cp "$YZ/build/out/viola" "$PKG/bin/viola"
cp "$YZ/build/out/zygiskd64" "$PKG/bin/zygiskd64"
cp "$YZ/build/out/zygiskd32" "$PKG/bin/zygiskd32"
cp "$YZ/build/out/yzctl" "$PKG/bin/yzctl"
cp "$YZ/build/out/libzygisk64.so" "$PKG/lib64/libzygisk.so"
cp "$YZ/build/out/libyloader64.so" "$PKG/lib64/libyloader.so"
cp "$YZ/build/out/libyukizncore64.so" "$PKG/lib64/libyukizncore.so"
cp "$YZ/build/out/libzygisk32.so" "$PKG/lib/libzygisk.so"
cp "$YZ/build/out/libyloader32.so" "$PKG/lib/libyloader.so"
cp "$YZ/build/out/libyukizncore32.so" "$PKG/lib/libyukizncore.so"
find "$PKG" -type f \( -iname 'license*' -o -iname 'notice*' -o -iname 'copying*' \) -delete
sed -i 's/^versionCode=.*/versionCode=10001/' "$PKG/module.prop"
sed -i 's/^name=.*/name=YukiZygisk/' "$PKG/module.prop"
chmod 0755 "$PKG/bin/viola" "$PKG/bin/zygiskd64" "$PKG/bin/zygiskd32" "$PKG/bin/yzctl" \
	"$PKG/post-fs-data.sh" "$PKG/late-load.sh" "$PKG/boot-completed.sh" \
	"$PKG/customize.sh" "$PKG/action.sh"
chmod 0644 "$PKG/module.prop" "$PKG"/lkm/*.ko "$PKG"/lib64/*.so "$PKG"/lib/*.so

cc -std=c11 -O2 \
	-I"$YZ/shared/viola" \
	-I"$YZ/shared/viola/vendor/libecc/include" \
	-I"$YZ/build/viola" \
	"$YZ/userspace/viola/host_verify.c" \
	"$YZ/shared/viola/viola.c" \
	"$YZ/shared/viola/viola_libecc.c" \
	-o "$YZ/build/out/viola-host"
python3 "$YZ/tools/viola.py" sign \
	--context "$YZ/build/viola" --module-dir "$PKG" \
	--verifier "$YZ/build/out/viola-host" --homedir "$GNUPGHOME"
python3 "$YZ/tools/module_checksums.py" "$PKG"

ZIP="$GITHUB_WORKSPACE/YukiZygisk.zip"
rm -f "$ZIP"
find "$PKG" -type f -exec touch -t 198001010000 {} +
(
	cd "$PKG"
	LC_ALL=C find . -type f -print | LC_ALL=C sort | zip -qX "$ZIP" -@
)
echo "private module: $ZIP"
