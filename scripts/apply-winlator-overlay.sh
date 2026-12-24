#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="${ROOT_DIR}/winlator-app"
JAVA_DIR="${APP_DIR}/app/src/main/java/com/winlator/xenvironment/components"
DISPATCHER_OVERLAY="${ROOT_DIR}/overlay/com/winlator/xenvironment/components/NativeGuestDispatcher.java"
DISPATCHER_TARGET="${JAVA_DIR}/NativeGuestDispatcher.java"
LAUNCHER="${JAVA_DIR}/GuestProgramLauncherComponent.java"
ROOTFS_INSTALLER="${APP_DIR}/app/src/main/java/com/winlator/xenvironment/RootFSInstaller.java"
TAR_UTILS="${APP_DIR}/app/src/main/java/com/winlator/core/TarCompressorUtils.java"

[[ -d "${APP_DIR}" ]] || { echo "Missing winlator-app checkout" >&2; exit 1; }
[[ -f "${DISPATCHER_OVERLAY}" ]] || { echo "Missing ARM64 dispatcher overlay" >&2; exit 1; }
[[ -f "${LAUNCHER}" ]] || { echo "Missing upstream launcher: ${LAUNCHER}" >&2; exit 1; }
[[ -f "${ROOTFS_INSTALLER}" ]] || { echo "Missing upstream RootFSInstaller: ${ROOTFS_INSTALLER}" >&2; exit 1; }
[[ -f "${TAR_UTILS}" ]] || { echo "Missing upstream TarCompressorUtils: ${TAR_UTILS}" >&2; exit 1; }

mkdir -p "${JAVA_DIR}"
cp "${DISPATCHER_OVERLAY}" "${DISPATCHER_TARGET}"

python3 - "${LAUNCHER}" "${ROOTFS_INSTALLER}" "${TAR_UTILS}" "${APP_DIR}" <<'PY'
import pathlib
import re
import sys

launcher = pathlib.Path(sys.argv[1])
rootfs = pathlib.Path(sys.argv[2])
tar_utils = pathlib.Path(sys.argv[3])
app_dir = pathlib.Path(sys.argv[4])

# 1. Patch GuestProgramLauncherComponent.java
text = launcher.read_text(encoding="utf-8")
pattern = r'String command\s*=\s*rootDir\+"/usr/local/bin/box64 "\+guestExecutable;'
replacement = 'String command = NativeGuestDispatcher.buildCommand(rootDir, guestExecutable);'
text2, count = re.subn(pattern, replacement, text, count=1)
if count != 1:
    raise SystemExit("Could not locate upstream Box64 launch command; refusing to patch")

# Inject native Wine env vars right after command selection and ONLY when native Wine is actually launched.
exec_anchor = '        return ProcessHelper.exec(command, envVars, rootDir, (status) -> {\n'
arm_env = '''        if (NativeGuestDispatcher.usesNativeWine(rootDir, command)) {
            if (!envVars.has("GLIBC_TUNABLES")) envVars.put("GLIBC_TUNABLES", "glibc.malloc.mmap_threshold=1");
            if (!envVars.has("MALLOC_MMAP_THRESHOLD_")) envVars.put("MALLOC_MMAP_THRESHOLD_", "0");
            if (!envVars.has("WINEDLLPATH")) envVars.put("WINEDLLPATH", rootDir+"/usr/local/lib/wine");
            if (!envVars.has("WINESERVER")) envVars.put("WINESERVER", rootDir+"/usr/local/bin/wineserver");
            if (!envVars.has("WINELOADER")) envVars.put("WINELOADER", rootDir+"/usr/local/bin/wine");
            if (!envVars.has("HODLL64")) envVars.put("HODLL64", "libarm64ecfex.dll");
            if (!envVars.has("HODLL")) envVars.put("HODLL", "wowbox64.dll");
            envVars.put("LD_LIBRARY_PATH", rootDir+"/usr/local/lib:"+rootDir+"/usr/local/lib/wine/aarch64-unix:"+rootDir+"/usr/lib/aarch64-linux-gnu:"+rootDir+"/lib:"+rootFS.getLibDir().getPath());
        }

''' + exec_anchor
if exec_anchor not in text2:
    raise SystemExit("Could not locate ProcessHelper.exec block; refusing to patch")
text2 = text2.replace(exec_anchor, arm_env, 1)
launcher.write_text(text2, encoding="utf-8")

# 2. Patch RootFSInstaller.java
text = rootfs.read_text(encoding="utf-8")
text2, count = re.subn(r'LATEST_VERSION = \d+', 'LATEST_VERSION = 44', text, count=1)
if count != 1:
    raise SystemExit("Unexpected RootFSInstaller version; refusing to patch")

needle = '''            boolean success = TarCompressorUtils.extract(TarCompressorUtils.Type.ZSTD, activity, FILENAME, rootDir, (file, size) -> {\n'''
if needle not in text2:
    raise SystemExit("Could not locate rootfs extraction block; refusing to patch")

marker = '''            });\n\n            if (success) {\n'''
replacement2 = '''            });

            if (success) {
                boolean hasNativeWineAsset = false;
                try (java.io.InputStream assetCheck = activity.getAssets().open("native_arm64_wine.tzst")) {
                    hasNativeWineAsset = true;
                }
                catch (java.io.IOException ignored) {}

                if (hasNativeWineAsset) {
                    boolean nativeWineSuccess = TarCompressorUtils.extract(TarCompressorUtils.Type.ZSTD, activity, "native_arm64_wine.tzst", rootDir);
                    File nativeWine = new File(rootDir, "/usr/local/bin/wine");
                    File nativeWineArm64 = new File(rootDir, "/usr/local/bin/wine-arm64");
                    if (nativeWine.exists()) {
                        nativeWine.setExecutable(true, false);
                        if (nativeWineArm64.exists() || FileUtils.isSymlink(nativeWineArm64)) nativeWineArm64.delete();
                        FileUtils.symlink("wine", nativeWineArm64.getPath());
                    }
                    File wineServer = new File(rootDir, "/usr/local/bin/wineserver");
                    if (wineServer.exists()) wineServer.setExecutable(true, false);
                    File wine64 = new File(rootDir, "/usr/local/bin/wine64");
                    if (wine64.exists()) wine64.setExecutable(true, false);
                    File unixWine = new File(rootDir, "/usr/local/lib/wine/aarch64-unix/wine");
                    if (unixWine.exists()) unixWine.setExecutable(true, false);
                    File unixPreloader = new File(rootDir, "/usr/local/lib/wine/aarch64-unix/wine-preloader");
                    if (unixPreloader.exists()) unixPreloader.setExecutable(true, false);
                    File optWineBinDir = new File(rootDir, "/opt/wine/bin");
                    if (optWineBinDir.isDirectory() && nativeWine.exists()) {
                        File optWineBin = new File(optWineBinDir, "wine");
                        if (optWineBin.exists() || FileUtils.isSymlink(optWineBin)) optWineBin.delete();
                        FileUtils.symlink("../../../usr/local/bin/wine", optWineBin.getPath());
                    }
                    if (optWineBinDir.isDirectory() && wineServer.exists()) {
                        File optWineServer = new File(optWineBinDir, "wineserver");
                        if (optWineServer.exists() || FileUtils.isSymlink(optWineServer)) optWineServer.delete();
                        FileUtils.symlink("../../../usr/local/bin/wineserver", optWineServer.getPath());
                    }
                    success = nativeWineSuccess;
                }
            }

            if (success) {
'''
if marker not in text2:
    raise SystemExit("Could not locate rootfs success block; refusing to patch")
text3 = text2.replace(marker, replacement2, 1)
rootfs.write_text(text3, encoding="utf-8")

# 3. Harden TarCompressorUtils.java extraction (parent dirs, symlink overwrite, tar hardlinks)
tar_text = tar_utils.read_text(encoding="utf-8")
old_extract_body = '''                else {
                    if (entry.isSymbolicLink()) {
                        FileUtils.symlink(entry.getLinkName(), file.getAbsolutePath());
                    }
                    else {
                        try (BufferedOutputStream outStream = new BufferedOutputStream(new FileOutputStream(file), StreamUtils.BUFFER_SIZE)) {
                            if (!StreamUtils.copy(tar, outStream)) return false;
                        }
                    }
                }'''
new_extract_body = '''                else {
                    File parentDir = file.getParentFile();
                    if (parentDir != null && !parentDir.isDirectory()) parentDir.mkdirs();
                    if (entry.isSymbolicLink()) {
                        if (file.exists() || FileUtils.isSymlink(file)) file.delete();
                        FileUtils.symlink(entry.getLinkName(), file.getAbsolutePath());
                    }
                    else if (entry.isLink()) {
                        File linkTarget = new File(destination, entry.getLinkName());
                        if (!linkTarget.exists()) return false;
                        if (file.exists() || FileUtils.isSymlink(file)) file.delete();
                        if (!FileUtils.copy(linkTarget, file)) return false;
                    }
                    else {
                        try (BufferedOutputStream outStream = new BufferedOutputStream(new FileOutputStream(file), StreamUtils.BUFFER_SIZE)) {
                            if (!StreamUtils.copy(tar, outStream)) return false;
                        }
                    }
                }'''
if old_extract_body not in tar_text:
    raise SystemExit("Could not locate TarCompressorUtils extraction body; refusing to patch")
tar_utils.write_text(tar_text.replace(old_extract_body, new_extract_body, 1), encoding="utf-8")
print("Patched TarCompressorUtils.java for parent dirs, symlink replacement, and hardlinks")

# 4. Fix upstream missing IntArray_indexOf using word-boundary matching (do not match SparseIntArray_indexOfKey)
arrays_h = app_dir / "app/src/main/cpp/winlator/include/arrays.h"
arrays_c = app_dir / "app/src/main/cpp/winlator/src/arrays.c"
if arrays_h.is_file():
    text = arrays_h.read_text(encoding="utf-8")
    if not re.search(r'\bIntArray_indexOf\b', text):
        decl = "extern int IntArray_indexOf(IntArray* intArray, int value);"
        anchor = "extern void IntArray_sort(IntArray* intArray);"
        if anchor in text:
            text = text.replace(anchor, anchor + "\n" + decl, 1)
        else:
            idx = text.rfind("#endif")
            if idx == -1:
                raise SystemExit("Could not find #endif in arrays.h")
            text = text[:idx] + decl + "\n\n" + text[idx:]
        arrays_h.write_text(text, encoding="utf-8")
        print("Patched arrays.h with extern IntArray_indexOf declaration")

if arrays_c.is_file():
    text = arrays_c.read_text(encoding="utf-8")
    if not re.search(r'\bIntArray_indexOf\b', text):
        func = """
int IntArray_indexOf(IntArray* intArray, int value) {
    if (!intArray || !intArray->values) return -1;
    for (int i = 0; i < intArray->size; i++) {
        if (intArray->values[i] == value) return i;
    }
    return -1;
}
"""
        arrays_c.write_text(text + "\n" + func, encoding="utf-8")
        print("Patched arrays.c with IntArray_indexOf definition")

# 5. Configure packagingOptions to handle duplicate JNI library symbols across CMake and prebuilts
build_gradle = app_dir / "app/build.gradle"
if build_gradle.is_file():
    text = build_gradle.read_text(encoding="utf-8")
    if "packagingOptions" not in text:
        packaging_block = """

    packagingOptions {
        jniLibs {
            pickFirsts += ['**/*.so']
        }
    }"""
        text2, count = re.subn(r"(ndkVersion\s+'[^']+')", r"\1" + packaging_block, text, count=1)
        if count == 1:
            build_gradle.write_text(text2, encoding="utf-8")
            print("Patched app/build.gradle with packagingOptions jniLibs pickFirsts")
PY

echo "Applied Project1 ARM64 runtime and launcher overlays."
