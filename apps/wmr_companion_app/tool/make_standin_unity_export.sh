#!/usr/bin/env bash
# Write a stand-in `unityLibrary` for the release rehearsal on pull requests.
#
# The approved Unity export and VITURE's SDK are private, and the key that reads
# them is only available to a `v*` tag. This stand-in holds no vendor code. It
# carries the names that the release APK must keep: the vendor and Unity classes
# behind the R8 -keep rules, the activities, the manifest metadata, the native
# library names and the Unity data files. tool/check_unified_apk.py therefore
# runs unchanged on an APK built with it.
#
# It cannot show a problem that comes from the real vendor code, such as a class
# that a new SDK version no longer finds, and it does not prove the com.viture
# and android.hardware.display keep rules. The tag build is the first with the
# real vendor code. Never publish an APK built with this export.
#
#   tool/make_standin_unity_export.sh <new directory>
#   tool/install_unity_export.sh unified <new directory>
#
# Needs ANDROID_NDK_HOME.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 <new directory>" >&2; exit 64; }
: "${ANDROID_NDK_HOME:?ANDROID_NDK_HOME must point at the pinned NDK}"
[ ! -e "$1" ] || { echo "FAIL: $1 already exists" >&2; exit 1; }

library="$1/unityLibrary"
main="$library/src/main"
libs="$main/jniLibs/arm64-v8a"
data="$main/assets/bin/Data"
mkdir -p "$libs" "$data/Managed/Metadata" \
  "$data/UnitySubsystems/VitureUnityXR" "$data/UnitySubsystems/XREALXRPlugin"

cat > "$library/build.gradle" <<'GRADLE'
apply plugin: 'com.android.library'

android {
    namespace "com.unity3d.player"
    ndkVersion "0"
    compileSdk 35
    defaultConfig {
        minSdk 33
    }
    compileOptions {
        sourceCompatibility JavaVersion.VERSION_17
        targetCompatibility JavaVersion.VERSION_17
    }
}
GRADLE

cat > "$main/AndroidManifest.xml" <<'XML'
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application>
        <meta-data android:name="com.viture.xr.sdk_version" android:value="0.9.0" />
        <meta-data android:name="com.viture.xr.dof" android:value="6dof" />
        <meta-data android:name="com.nreal.supportDevices" android:value="stand-in" />
        <!-- Exported and launchable, as the vendors ship them.
             install_unity_export.sh unexports them. The app's unified manifest
             removes a launcher filter only if the filter has exactly these
             actions and categories. -->
        <activity android:name="com.unity3d.player.UnityPlayerActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
        <activity android:name="ai.nreal.activitylife.NRXRActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
                <category android:name="android.intent.category.LEANBACK_LAUNCHER" />
                <category android:name="android.intent.category.DEFAULT" />
            </intent-filter>
        </activity>
        <activity android:name="ai.nreal.activitylife.UnityPlayerActivity" android:exported="true" />
    </application>
</manifest>
XML

# java_class <qualified name> [superclass]
java_class() {
  local package="${1%.*}" name="${1##*.}"
  local dir="$main/java/${package//.//}"
  mkdir -p "$dir"
  printf 'package %s;\n\npublic class %s%s {}\n' \
    "$package" "$name" "${2:+ extends $2}" > "$dir/$name.java"
}
# No app code links UnityPlayer or GlassesInitProvider, so only the -keep rules
# hold them in a release build.
java_class com.unity3d.player.UnityPlayer
java_class com.unity3d.player.UnityPlayerActivity android.app.Activity
java_class ai.nreal.activitylife.NRXRActivity android.app.Activity
java_class ai.nreal.activitylife.UnityPlayerActivity android.app.Activity
java_class com.xreal.glassesdisplayplugevent.provider.GlassesInitProvider
java_class android.hardware.display.DisplayManager

# Real, hardened ELF files: Gradle strips them and MobSF parses them.
clang="$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin/aarch64-linux-android33-clang)"
for lib in unity VitureUnityXR XREALXRPlugin; do
  printf '%s\n' '#include <string.h>' \
    'int standin(const char *s) { char b[64]; strncpy(b, s, 63); b[63] = 0; return (int)strlen(b); }' |
    "$clang" -x c - -shared -fPIC -O1 -fstack-protector-all -D_FORTIFY_SOURCE=2 \
      -Wl,-z,relro,-z,now,-z,noexecstack -Wl,-z,max-page-size=16384 \
      -Wl,-soname,"lib$lib.so" -o "$libs/lib$lib.so"
done

echo '{"name": "VITURE XR Plugin", "version": "0.9.0"}' \
  > "$data/UnitySubsystems/VitureUnityXR/UnitySubsystemsManifest.json"
echo '{"name": "XREAL XR Plugin", "version": "3.1.0"}' \
  > "$data/UnitySubsystems/XREALXRPlugin/UnitySubsystemsManifest.json"
printf '%s\n' playerHosted loaderStarted firstFrame \
  WmrTrackingUnifiedBridge VendorLoaderGate VendorRelayDispatch \
  > "$data/Managed/Metadata/global-metadata.dat"

echo "Wrote a stand-in Unity export to $library"
