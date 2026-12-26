#!/bin/zsh
# Builds build/Clot.app. `./build.sh test` runs the checks instead.
# Needs Blood 0.0.22 (https://github.com/anomalyco/blood) and Xcode's command line tools.
set -euo pipefail
cd "${0:A:h}"
PATH="$HOME/.blood/bin:$PATH"
export BLOOD_TOOLCHAIN="${BLOOD_TOOLCHAIN:-0.0.22}"  # a newer Blood refuses the older pin in package.blood otherwise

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
if [[ ! -f vendor/lib/libclotspeech.dylib || speech.swift -nt vendor/lib/libclotspeech.dylib || build.sh -nt vendor/lib/libclotspeech.dylib ]]; then
  swiftc -O -swift-version 6 -parse-as-library -emit-library -module-name ClotSpeech \
    -target arm64-apple-macos26.0 speech.swift -o vendor/lib/libclotspeech.dylib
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
  python3 - <<'PY'
import glob, re, sys

try:
    raw_names = open("test-names.txt", encoding="utf-8").read().splitlines()
except OSError as e:
    sys.exit(f"test-names check failed: cannot read test-names.txt: {e}")

allowed = {line.strip().lower() for line in raw_names if line.strip() and not line.strip().startswith("#")}
if not allowed:
    sys.exit("test-names check failed: test-names.txt is empty")

def decode_blood_str(src, start):
    """Parse a double-quoted string starting at index `start` (pointing at opening quote)."""
    out = []
    i = start + 1
    n = len(src)
    while i < n:
        ch = src[i]
        if ch == '"':
            return "".join(out), i + 1
        if ch == '\\' and i + 1 < n:
            nxt = src[i + 1]
            if nxt == 'n': out.append('\n'); i += 2
            elif nxt == 'r': out.append('\r'); i += 2
            elif nxt == 't': out.append('\t'); i += 2
            elif nxt == '"': out.append('"'); i += 2
            elif nxt == '\\': out.append('\\'); i += 2
            elif nxt == 'u' and i + 2 < n and src[i + 2] == '{':
                end = src.find('}', i + 3)
                if end == -1:
                    return None, i
                out.append(chr(int(src[i + 3:end], 16)))
                i = end + 1
            else:
                out.append(nxt); i += 2
        else:
            out.append(ch); i += 1
    return None, i

def iter_test_blocks(src):
    for m in re.finditer(r'(?m)^\s*test\s+"[^"]*"\s*\{', src):
        i = m.end()
        depth = 1
        n = len(src)
        while i < n and depth > 0:
            ch = src[i]
            if ch == '/' and i + 1 < n and src[i + 1] == '/':
                nl = src.find('\n', i)
                i = n if nl == -1 else nl + 1
            elif ch == '"':
                _, i = decode_blood_str(src, i)
            elif ch == '{':
                depth += 1; i += 1
            elif ch == '}':
                depth -= 1; i += 1
            else:
                i += 1
        yield m.end(), i

errors = []
calls = 0
for path in sorted(glob.glob("*.blood")):
    src = open(path, encoding="utf-8").read()
    for b_start, b_end in iter_test_blocks(src):
        block = src[b_start:b_end]
        for m in re.finditer(r'\b(parse_terms|parse_rules)\s*\(', block):
            calls += 1
            fn = m.group(1)
            abs_pos = b_start + m.start()
            lineno = src.count('\n', 0, abs_pos) + 1
            arg_i = m.end()
            while arg_i < len(block) and block[arg_i] in ' \t\r\n':
                arg_i += 1
            if arg_i >= len(block) or block[arg_i] != '"':
                errors.append(f"{path}:{lineno}: {fn}(...) in a test must take a string literal of names from test-names.txt")
                continue
            val, end_i = decode_blood_str(block, arg_i)
            if val is None:
                errors.append(f"{path}:{lineno}: {fn}(...) has an unterminated string literal")
                continue
            while end_i < len(block) and block[end_i] in ' \t\r\n':
                end_i += 1
            if end_i >= len(block) or block[end_i] != ')':
                errors.append(f"{path}:{lineno}: {fn}(...) in a test must take a single string literal")
                continue
            for line in val.splitlines():
                if fn == "parse_terms":
                    t = line.strip()
                    if not t or t.startswith("#"):
                        continue
                    if t.lower() not in allowed:
                        errors.append(f"{path}:{lineno}: parse_terms uses name not in test-names.txt: {t!r}")
                else:
                    if line.startswith("#") or "=>" not in line:
                        continue
                    left, right = line.split("=>", 1)
                    for side in (left.strip(), right.strip()):
                        if side and side.lower() not in allowed:
                            errors.append(f"{path}:{lineno}: parse_rules uses name not in test-names.txt: {side!r}")

if errors:
    print("\n".join(errors), file=sys.stderr)
    sys.exit(1)
print(f"ok: test names ({calls} parse_terms/parse_rules calls checked against test-names.txt)")
PY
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
sign_opts=(--timestamp=none)
[[ -n $id && $id != - ]] && sign_opts+=(-o runtime)
for f in $app/Contents/MacOS/lib/*.dylib; do codesign -f -s "${id:--}" "${sign_opts[@]}" $f; done
codesign -f -s "${id:--}" "${sign_opts[@]}" --entitlements entitlements.plist $app
codesign --verify --strict --deep $app
print "built $app"
