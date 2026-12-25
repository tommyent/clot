#!/bin/zsh
# Builds build/Clot.app. `./build.sh test` runs the checks instead.
# Needs Blood 0.0.22 (https://github.com/anomalyco/blood) and Xcode's command line tools.
set -euo pipefail
cd "${0:A:h}"
PATH="$HOME/.blood/bin:$PATH"

TC=0.6.0
TC_SHA=fd0449374270bf29e38669dbb503d9ab646b0ee6f04a6fff208f2e76c41bde2a
TC_H_SHA=0805c6208f32446bb9fea011861062c6557ca035c9d939146dd42b0c0a5b7312
native=vendor/transcribe-native-macos-arm64-metal
if [[ ! -f vendor/lib/libtranscribe.dylib || ! -f vendor/include/transcribe.h ]]; then
  mkdir -p vendor/lib vendor/include
  tgz=vendor/transcribe-$TC.tar.gz
  curl -fsSL -o $tgz "https://github.com/handy-computer/transcribe.cpp/releases/download/v$TC/transcribe-native-$TC-macos-arm64-metal.tar.gz"
  print "$TC_SHA  $tgz" | shasum -a 256 -c -
  tar -xzf $tgz -C vendor
  cp $native/*.dylib vendor/lib/
  curl -fsSL -o vendor/transcribe.h "https://raw.githubusercontent.com/handy-computer/transcribe.cpp/v$TC/include/transcribe.h"
  print "$TC_H_SHA  vendor/transcribe.h" | shasum -a 256 -c -
  cp vendor/transcribe.h vendor/include/transcribe.h
fi
if [[ speech.swift -nt vendor/lib/libclotspeech.dylib ]]; then
  swiftc -O -swift-version 6 -parse-as-library -emit-library -module-name ClotSpeech \
    -target arm64-apple-macos27.0 speech.swift -o vendor/lib/libclotspeech.dylib
fi
# Tests run from Blood's own folders, so here the two libraries carry their full path. The app gets @rpath below.
direct=(libclotspeech.dylib libtranscribe.dylib)
for l in $direct; do
  if [[ $(otool -D vendor/lib/$l | tail -1) != "$PWD/vendor/lib/$l" ]]; then
    install_name_tool -id "$PWD/vendor/lib/$l" vendor/lib/$l 2>/dev/null
    codesign -f -s - vendor/lib/$l
  fi
done

if [[ ${1:-} == test ]]; then
  blood check
  blood lint
  blood test
  exit
fi

blood build --release -o build/clot
app=build/Clot.app
mkdir -p $app/Contents/MacOS/lib $app/Contents/Resources
cp Info.plist $app/Contents/
rm -f $app/Contents/Resources/*.wav(N)
cp sounds/*.wav $app/Contents/Resources/
set=build/icon.iconset
mkdir -p $set
for s in 16 32 128 256 512; do
  sips -z $s $s icon.png --out $set/icon_${s}x$s.png > /dev/null
  sips -z $((s * 2)) $((s * 2)) icon.png --out $set/icon_${s}x$s@2x.png > /dev/null
done
iconutil -c icns -o $app/Contents/Resources/icon.icns $set
cp build/clot $app/Contents/MacOS/clot
cp vendor/lib/*.dylib $app/Contents/MacOS/lib/
cp -R $native/licenses $app/Contents/Resources/
for l in $direct; do
  install_name_tool -change "$PWD/vendor/lib/$l" @rpath/$l $app/Contents/MacOS/clot 2>/dev/null
  install_name_tool -id @rpath/$l $app/Contents/MacOS/lib/$l 2>/dev/null
done
# A stable identity keeps macOS's microphone and Accessibility grants across builds.
id=${CLOT_SIGN:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $2; exit}')}
for f in $app/Contents/MacOS/lib/*.dylib; do codesign -f -s "${id:--}" --timestamp=none -o runtime $f; done
codesign -f -s "${id:--}" --timestamp=none -o runtime --entitlements entitlements.plist $app
codesign --verify --strict --deep $app
print "built $app"
