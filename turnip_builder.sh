#!/bin/bash -e

#Define variables
green='\033[0;32m'
red='\033[0;31m'
nocolor='\033[0m'
deps="meson ninja patchelf unzip curl flex bison zip glslang glslangValidator gcc g++ lld tar xz ccache pkg-config python3"
workdir="$(pwd)/turnip_workdir"
magiskdir="$workdir/turnip_module"
gccdir="android-gcc-cross"
sdkver="34"
mesasrc="https://gitlab.freedesktop.org/mesa/mesa/-/archive/main/mesa-main.zip"

clear

#There are 4 functions here, simply comment to disable.
#You can insert your own function and make a pull request.
run_all(){
	check_deps
	prepare_workdir
	build_lib_for_android
	port_lib_for_magisk
	port_lib_for_adrenotools
}

check_deps(){
	echo "Checking system for required Dependencies ..."
		for deps_chk in $deps;
			do
				sleep 0.25
				if command -v "$deps_chk" >/dev/null 2>&1 ; then
					echo -e "$green - $deps_chk found $nocolor"
				else
					echo -e "$red - $deps_chk not found, can't countinue. $nocolor"
					deps_missing=1
				fi;
			done

	if command -v python3 >/dev/null 2>&1; then
		for pymod in mako yaml packaging; do
			if python3 -c "import ${pymod}" >/dev/null 2>&1; then
				echo -e "$green - python3-${pymod} found $nocolor"
			else
				echo -e "$red - python3 module '${pymod}' not found. Install with: sudo apt install python3-mako python3-yaml python3-packaging $nocolor"
				deps_missing=1
			fi
		done
	fi

	if [ "${deps_missing:-0}" == "1" ]
		then echo "Please install missing dependencies" && exit 1
	fi
}

prepare_workdir(){
	host_arch="$(uname -m)"
	case "$host_arch" in
		x86_64)
			gcc_host="x86_64-unknown-linux-gnu"
			;;
		aarch64|arm64)
			# Use Bionic toolchain only for native Termux; glibc distros (incl. Cortex) need -gnu
			if [ "$(uname -o 2>/dev/null)" = "Android" ] && ! ldd --version 2>&1 | grep -qiE 'glibc|gnu libc'; then
				gcc_host="aarch64-unknown-linux-android"
			else
				gcc_host="aarch64-unknown-linux-gnu"
			fi
			;;
		*)
			echo -e "$red Unsupported host architecture: $host_arch (expected x86_64 or aarch64/arm64) $nocolor"
			exit 1
			;;
	esac
	gccver="https://github.com/AmanoTeam/android-gcc-cross/releases/latest/download/${gcc_host}.tar.xz"
	echo -e "$green Detected host: $host_arch ($gcc_host) $nocolor" $'\n'

	echo "Preparing work directory ..." $'\n'
		mkdir -p "$workdir" && cd "$_"

	echo "Downloading Android GCC toolchain ..." $'\n'
		curl -sSL --fail "$gccver" --output "${gccdir}.tar.xz"
	echo "Extracting Android GCC toolchain ..." $'\n'
		tar -xf "${gccdir}.tar.xz"
		rm -f "${gccdir}.tar.xz"

	echo "Downloading mesa source ..." $'\n'
		curl -sSL --fail "$mesasrc" --output mesa-main.zip
	echo "Extracting mesa source ..." $'\n'
		unzip mesa-main.zip &> /dev/null
		rm -f mesa-main.zip
		cd mesa-main
}


build_lib_for_android(){
	# Mesa adds Clang/LLD-only TLS flags for Android SDK >= 29; strip them for GCC
	sed -i "/-fno-emulated-tls/d; /-Wl,-plugin-opt=-emulated-tls=0/d" meson.build

	# Resolve target Android GCC binaries without polluting host CC/CXX
	export PINO_STATIC_RUNTIME=true
	eval "$(
		PATH="$workdir/$gccdir/bin:$PATH"
		source "$workdir/$gccdir/build/autotools/aarch64-unknown-linux-android${sdkver}.sh"
		printf 'TARGET_CC=%q\nTARGET_CXX=%q\nTARGET_AR=%q\nTARGET_STRIP=%q\n' \
			"$(command -v "$CC")" "$(command -v "$CXX")" "$(command -v "$AR")" "$(command -v "$STRIP")"
	)"

	echo "Generating build files ..." $'\n'
		mkdir -p "$workdir/$gccdir/pkg-config"
		cat <<EOF >"android-aarch64.txt"
[binaries]
ar = '$TARGET_AR'
c = ['ccache', '$TARGET_CC']
cpp = ['ccache', '$TARGET_CXX', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-static-libstdc++', '-Wno-error=c++11-narrowing']
c_ld = 'lld'
cpp_ld = 'lld'
strip = '$TARGET_STRIP'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$workdir/$gccdir/pkg-config', '/usr/bin/pkg-config']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

		cat <<EOF >"native.txt"
[binaries]
c = ['ccache', 'gcc']
cpp = ['ccache', 'g++']
ar = 'ar'
strip = 'strip'
c_ld = 'lld'
cpp_ld = 'lld'
EOF

		CC=gcc CXX=g++ meson setup build-android-aarch64 \
			--cross-file "android-aarch64.txt" \
			--native-file "native.txt" \
			-Doptimization=2 \
			-Ddebug=false \
			-Db_ndebug=true \
			-Dplatforms=android \
			-Dplatform-sdk-version="$sdkver" \
			-Dandroid-stub=true \
			-Dgallium-drivers= \
			-Dvulkan-drivers=freedreno \
			-Dvulkan-beta=true \
			-Dfreedreno-kmds=kgsl \
			-Dc_args=-mtls-dialect=desc \
			-Dcpp_args=-mtls-dialect=desc \
			-Dstrip=true \
			-Degl=disabled &> "$workdir/meson_log"

	echo "Compiling build files ..." $'\n'
		ninja -C build-android-aarch64 &> "$workdir/ninja_log"

	if ! [ -a "$workdir"/mesa-main/build-android-aarch64/src/freedreno/vulkan/libvulkan_freedreno.so ]; then
		echo -e "$red Build failed! $nocolor" && exit 1
	fi
}

port_lib_for_magisk(){
	echo "Using patchelf to match soname ..." $'\n'
		cp "$workdir"/mesa-main/build-android-aarch64/src/freedreno/vulkan/libvulkan_freedreno.so "$workdir"
		cd "$workdir"
		patchelf --set-soname vulkan.turnip.so libvulkan_freedreno.so
		mv libvulkan_freedreno.so vulkan.turnip.so

	echo "Prepare magisk module structure ..." $'\n'
		p1="system/vendor/lib64/hw"
		mkdir -p "$magiskdir" && cd "$_"
		mkdir -p "$p1"

		meta="META-INF/com/google/android"
		mkdir -p "$meta"

		cat <<EOF >"$meta/update-binary"
#################
# Initialization
#################
umask 022
ui_print() { echo "\$1"; }
OUTFD=\$2
ZIPFILE=\$3
. /data/adb/magisk/util_functions.sh
install_module
exit 0
EOF

		cat <<EOF >"$meta/updater-script"
#MAGISK
EOF

		cat <<EOF >"module.prop"
id=turnip
name=turnip
version=$(cat $workdir/mesa-main/VERSION)
versionCode=$(cat $workdir/mesa-main/VERSION | tr -cd '0-9')
author=MrMiy4mo
description=Turnip is an open-source vulkan driver for devices with adreno GPUs.
updateJson=https://github.com/ilhan-athn7/freedreno_turnip-CI/releases/download/github_run/update.json
EOF

		cat <<EOF >"system.prop"
debug.hwui.renderer=skiagl
ro.hardware.vulkan=turnip
EOF

		cat <<EOF >"action.sh"
#!/system/bin/sh
if getprop ro.hardware.vulkan | grep -q "adreno"; then
    resetprop ro.hardware.vulkan turnip
    echo "Turnip is set as current vulkan driver."
else
    resetprop ro.hardware.vulkan adreno
    echo "Adreno is set as current vulkan driver."
fi
sleep 10
EOF

		cat <<EOF >"customize.sh"
set_perm_recursive \$MODPATH/system 0 0 0755 0644
set_perm \$MODPATH/system/vendor/lib64/hw/vulkan.turnip.so 0 0 0644
EOF

	echo "Copy necessary files from work directory ..." $'\n'
		cp "$workdir"/vulkan.turnip.so "$magiskdir"/"$p1"

	echo "Packing files in to magisk module ..." $'\n'
		zip -r "$workdir"/turnip.zip ./* &> /dev/null
		if ! [ -a "$workdir"/turnip.zip ];
			then echo -e "$red-Packing failed!$nocolor" && exit 1
			else echo -e "$green-All done, the module saved to;$nocolor" && echo "$workdir"/turnip.zip
		fi
}

port_lib_for_adrenotools(){
	libname=vulkan.freedreno.so
	echo "Using patchelf to match soname" $'\n'
		cp "$workdir"/mesa-main/build-android-aarch64/src/freedreno/vulkan/libvulkan_freedreno.so "$workdir"/$libname
		cd "$workdir"
		patchelf --set-soname $libname $libname
	echo "Preparing meta.json" $'\n'
		cat <<EOF > "meta.json"
{
	"schemaVersion": 1,
	"name": "freedreno_turnip-CI",
	"description": "$(date)",
	"author": "MrMiy4mo, kethen",
	"packageVersion": "1",
	"vendor": "Mesa",
	"driverVersion": "$(cat $workdir/mesa-main/VERSION)",
	"minApi": $sdkver,
	"libraryName": "$libname"
}
EOF

	zip -9 "$workdir"/turnip_adrenotools.zip $libname meta.json &> /dev/null
	if ! [ -a "$workdir"/turnip_adrenotools.zip ];
		then echo -e "$red-Packing turnip_adrenotools.zip failed!$nocolor" && exit 1
		else echo -e "$green-All done, the module saved to;$nocolor" && echo "$workdir"/turnip_adrenotools.zip
	fi
}

run_all
