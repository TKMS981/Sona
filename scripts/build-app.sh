#!/bin/zsh
# Sona.app を組み立てる（Apple Silicon / arm64 のみ）。
#
#   ./scripts/build-app.sh            # リリースビルド → build/Sona.app（Sona Vantage。AI 搭載）
#   ./scripts/build-app.sh debug      # デバッグビルド
#   WB_EDITION=air ./scripts/build-app.sh   # Sona Air（AI なし）→ build/Sona Air.app
#
# エディション（WB_EDITION）:
#   vantage（既定）: これまでと同じ build/Sona.app。llama.framework（ローカルの言語モデル）を同梱する。
#   air: AI の機能・モデル・推論エンジンを含めない。llama.framework を同梱せず、実行ファイルが llama.cpp と
#        FoundationModels にリンクしていないことを確かめる。Bundle ID は com.example.WhisperBatch.Air
#        （Vantage と並べて入れられる。設定・モデルは Air のコンテナに別に持つ）。権限は Vantage と同じ。
#
# Xcode がなくても Command Line Tools（Swift 6.2 以降・macOS 27 SDK）で動く。
#
# 署名:
#   既定はアドホック署名（ローカル実行・アドホック署名の DMG 用）。Hardened Runtime を付け、
#   com.apple.security.cs.disable-library-validation も付ける（アドホック署名には Team ID がなく、付けないと
#   同梱ライブラリを読み込めず起動しない）。Hardened Runtime により DYLD_INSERT_LIBRARIES などの環境変数での
#   ライブラリの注入は無効になる（付けないと、注入したライブラリがマイクなどの許可を受けたこのアプリとして動ける）。
#   この例外はアドホック署名のときだけ付ける。README の「Hardened Runtime での動作」を参照。
#   環境変数 WB_SIGN_IDENTITY に Developer ID の証明書名を指定すると、アプリと同梱ライブラリを
#   その証明書で署名し、Hardened Runtime（--options runtime）と署名時刻（--timestamp）を付ける。
#     WB_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build-app.sh
#   同梱ライブラリを先に、アプリ本体を最後に、同じ証明書で署名する（同じ Team ID なので、
#   Hardened Runtime のライブラリ検証のもとでも読み込める）。公証は scripts/make-dmg.sh で行う。
#
#   WB_DISABLE_LIBRARY_VALIDATION=1（通常の配布では使わない）:
#     アプリに com.apple.security.cs.disable-library-validation を付け、Apple・同じ Team ID 以外が署名した
#     ライブラリも読み込めるようにする。広い例外なので、必要性を確かめたときだけ明示的に指定する。
#     WB_SIGN_IDENTITY と併用したときだけ有効（アドホック署名では常に付けるので、指定するとエラーにする）。
#     README の「Hardened Runtime での動作」を参照。
set -euo pipefail
cd "$(dirname "$0")/.."

config="${1:-release}"
edition="${WB_EDITION:-vantage}"
case "$edition" in
  vantage) app_name="Sona"; product="Sona" ;;
  air) app_name="Sona Air"; product="SonaAir" ;;
  *) echo "WB_EDITION は vantage か air で指定してください: $edition" >&2; exit 1 ;;
esac
out_dir="build"
app="$out_dir/$app_name.app"
identity="${WB_SIGN_IDENTITY:-}"
disable_lv="${WB_DISABLE_LIBRARY_VALIDATION:-0}"
if [[ "$disable_lv" != "0" && "$disable_lv" != "1" ]]; then
  echo "WB_DISABLE_LIBRARY_VALIDATION は 0 か 1 で指定してください: $disable_lv" >&2
  exit 1
fi
if [[ "$disable_lv" == "1" && -z "$identity" ]]; then
  echo "WB_DISABLE_LIBRARY_VALIDATION=1 は WB_SIGN_IDENTITY（Developer ID 署名）と併用したときだけ使えます。" >&2
  exit 1
fi

# 証明書はビルドを始める前に確かめる（見つからないなら時間をかけてビルドしない）
if [[ -n "$identity" ]] && ! security find-identity -v -p codesigning | grep -qF "$identity"; then
  echo "署名用の証明書がキーチェーンに見つかりません: $identity" >&2
  echo "（security find-identity -v -p codesigning で表示される名前をそのまま指定してください）" >&2
  exit 1
fi

# MP3 エンコーダー（LAME）のソースを取得・検証する（取得済みなら何もしない）
./scripts/fetch-lame.sh

echo "==> swift build ($config, arm64, $edition)"
swift build -c "$config" --arch arm64 --product "$product"
swift build -c "$config" --arch arm64 --product SonaSkimHelper
bin_dir="$(swift build -c "$config" --arch arm64 --show-bin-path)"

exe="$bin_dir/$product"
helper="$bin_dir/SonaSkimHelper"
llama="$bin_dir/llama.framework"
framework="$bin_dir/whisper.framework"
lame="$bin_dir/libLAME.dylib"
sherpa="$bin_dir/libsherpa-onnx-c-api.dylib"
[[ -f "$exe" ]] || { echo "実行ファイルが見つかりません: $exe" >&2; exit 1; }
[[ -f "$helper" ]] || { echo "実行ファイルが見つかりません: $helper" >&2; exit 1; }
[[ -d "$framework" ]] || { echo "whisper.framework が見つかりません: $framework" >&2; exit 1; }
[[ -f "$lame" ]] || { echo "libLAME.dylib が見つかりません: $lame" >&2; exit 1; }
[[ -f "$sherpa" ]] || { echo "libsherpa-onnx-c-api.dylib が見つかりません: $sherpa" >&2; exit 1; }
if [[ "$edition" == "vantage" ]]; then
  [[ -d "$llama" ]] || { echo "llama.framework が見つかりません: $llama" >&2; exit 1; }
else
  # Air は AI の推論エンジンにリンクしない
  if otool -L "$exe" | grep -qE "llama\.framework|FoundationModels\.framework"; then
    echo "Sona Air の実行ファイルが AI の推論エンジン（llama.cpp / FoundationModels）にリンクしています" >&2
    exit 1
  fi
fi

echo "==> $app を作成"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp "App/Info.plist" "$app/Contents/Info.plist"
# 実行ファイルの名前は Info.plist（CFBundleExecutable）と同じ Sona にする
cp "$exe" "$app/Contents/MacOS/Sona"
if [[ "$edition" == "air" ]]; then
  # 表示名と Bundle ID を Air のものにする（App/Info.plist は変えず、組み立てたアプリの中のコピーを書き換える）
  plutil -replace CFBundleName -string "Sona Air" "$app/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "Sona Air" "$app/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string "com.example.WhisperBatch.Air" "$app/Contents/Info.plist"
fi
# リンク取り込み用の XPC サービス（Bundle ID はアプリの Bundle ID + .SkimHelper。SkimHelperName と同じ規則）
xpc="$app/Contents/XPCServices/SonaSkimHelper.xpc"
mkdir -p "$xpc/Contents/MacOS"
cp "$helper" "$xpc/Contents/MacOS/SonaSkimHelper"
bundle_id="$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")"
cp "App/SkimHelper-Info.plist" "$xpc/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$bundle_id.SkimHelper" "$xpc/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion; do
  plutil -replace "$key" -string "$(plutil -extract "$key" raw "$app/Contents/Info.plist")" "$xpc/Contents/Info.plist"
done
# シンボリックリンク構造を保ったままコピーする
ditto "$framework" "$app/Contents/Frameworks/whisper.framework"
# LAME は LGPL のため、差し替えできるよう動的ライブラリのまま同梱する
cp "$lame" "$app/Contents/Frameworks/libLAME.dylib"
# sherpa-onnx（ReazonSpeech の実行用、onnxruntime を静的に含む）
cp "$sherpa" "$app/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
fw_bins=("$app/Contents/Frameworks/whisper.framework/Versions/A/whisper" "$app/Contents/Frameworks/libsherpa-onnx-c-api.dylib")
# llama.cpp（ローカルの言語モデル。Vantage だけ）
if [[ "$edition" == "vantage" ]]; then
  ditto "$llama" "$app/Contents/Frameworks/llama.framework"
  fw_bins+=("$app/Contents/Frameworks/llama.framework/Versions/A/llama")
fi

# whisper.framework・sherpa-onnx・llama.framework は x86_64 も含むユニバーサルバイナリなので arm64 だけにする
for fw_bin in "${fw_bins[@]}"; do
  if lipo -archs "$fw_bin" | grep -q x86_64; then
    lipo "$fw_bin" -thin arm64 -output "$fw_bin.arm64"
    mv "$fw_bin.arm64" "$fw_bin"
  fi
done

# アプリ内の Frameworks を参照できるようにする
if ! otool -l "$app/Contents/MacOS/Sona" | grep -q "@executable_path/../Frameworks"; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$app/Contents/MacOS/Sona"
fi

cp "App/ThirdPartyNotices.txt" "$app/Contents/Resources/ThirdPartyNotices.txt"
cp "ThirdParty/LAME/Sources/CLAME/COPYING" "$app/Contents/Resources/LAME-COPYING.txt"
cp App/Licenses/*.txt "$app/Contents/Resources/"
# 表示文字列（日本語・英語）
for lproj in Localization/*.lproj; do
  ditto "$lproj" "$app/Contents/Resources/$(basename "$lproj")"
done
if [[ -f "App/AppIcon.icns" ]]; then
  cp "App/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
fi

# デバッグ用の参照情報（ソースやオブジェクトファイルの絶対パスを含む）を取り除く。
# 残すとビルドした Mac のユーザー名やフォルダ構成が配布物に含まれてしまう。
strip -S -x "$app/Contents/MacOS/Sona"
strip -S -x "$app/Contents/Frameworks/libLAME.dylib"
strip -S -x "$xpc/Contents/MacOS/SonaSkimHelper"

# 同梱ライブラリを先に、アプリ本体を最後に署名する
nested=(
  "$app/Contents/Frameworks/whisper.framework"
  "$app/Contents/Frameworks/libLAME.dylib"
  "$app/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
)
[[ "$edition" == "vantage" ]] && nested+=("$app/Contents/Frameworks/llama.framework")
entitlements="App/WhisperBatch.entitlements"

# ライブラリ検証の例外を付けた entitlements の一時ファイルを使う（App/WhisperBatch.entitlements は変えない）。
# 一時フォルダの後片付け（trap）は関数の外で設定する（zsh では関数の中の EXIT の trap は関数を抜けたときに動く）
sign_tmp="$(mktemp -d)"
trap 'rm -rf "$sign_tmp"' EXIT
use_lv_exception() {
  cp "$entitlements" "$sign_tmp/WhisperBatch.entitlements"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "$sign_tmp/WhisperBatch.entitlements"
  entitlements="$sign_tmp/WhisperBatch.entitlements"
}

if [[ -n "$identity" ]]; then
  echo "==> Developer ID 署名（Hardened Runtime・App Sandbox 有効）: $identity"
  if [[ "$disable_lv" == "1" ]]; then
    echo "    注意: ライブラリ検証を無効にします（com.apple.security.cs.disable-library-validation）。" >&2
    echo "          Apple・同じ Team ID 以外が署名したライブラリも読み込めるようになります。通常の配布では使いません。" >&2
    use_lv_exception
  fi
  expected_lv="$disable_lv"
  sign=(codesign --force --sign "$identity" --options runtime --timestamp)
else
  # アドホック署名には Team ID がないため、ライブラリ検証の例外がないと同梱ライブラリを読み込めない。
  # 例外を付けても Hardened Runtime により DYLD_* の環境変数は無視されるので、付けない（Hardened Runtime なし）より安全
  echo "==> アドホック署名（Hardened Runtime・ライブラリ検証の例外・App Sandbox 有効）"
  use_lv_exception
  expected_lv=1
  sign=(codesign --force --sign - --options runtime --timestamp=none)
fi
for item in "${nested[@]}"; do
  "${sign[@]}" "$item"
done
# XPC サービスには entitlements を付けない（App Sandbox の外で yt-dlp を起動するため）。Hardened Runtime は付ける
"${sign[@]}" "$xpc"
"${sign[@]}" --entitlements "$entitlements" "$app"
codesign --verify --strict --deep --verbose=1 "$app"
# ライブラリ検証の例外は、アドホック署名のときと、Developer ID 署名で指定したときだけ付いていること
app_entitlements="$(codesign --display --entitlements - --xml "$app" 2>/dev/null)"
if [[ "$app_entitlements" == *com.apple.security.cs.disable-library-validation* ]]; then
  has_lv_exception=1
else
  has_lv_exception=0
fi
if [[ "$has_lv_exception" != "$expected_lv" ]]; then
  echo "署名の entitlements が想定と違います（disable-library-validation: 想定 $expected_lv / 実際 $has_lv_exception）" >&2
  exit 1
fi
# Hardened Runtime が付いているか確認する（公証の必須条件。アドホック署名でもライブラリの注入を防ぐために付ける）
# （出力を変数に入れてから調べる。`codesign | grep -q` は pipefail のもとで、grep が先に終わると codesign が
# SIGPIPE で失敗し、有効でも「有効でない」と判定してしまう）
app_signature="$(codesign --display --verbose=2 "$app" 2>&1)"
[[ "$app_signature" == *"flags="*"runtime"* ]] || {
  echo "Hardened Runtime が有効になっていません" >&2
  exit 1
}

echo "==> 完了: $app"
lipo -archs "$app/Contents/MacOS/Sona"
