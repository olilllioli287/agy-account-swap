#!/bin/zsh
# 簽章並安裝 agy-swap 正式版 / Sign and install the release build of agy-swap.
#
# 為什麼要簽章：macOS 鑰匙圈的「永遠允許」綁在程式的簽章身分（identifier + 憑證）上。
# 每次重新編譯後若簽章身分不同，鑰匙圈就不認，會一直跳存取視窗。所以請固定使用同一個
# identifier 與同一張簽章憑證。
# Why: the Keychain "Always Allow" grant is bound to the code-signing identity. Re-signing with a
# different identifier or certificate makes every run prompt again, so keep both stable.
#
# 必要環境變數 / Required environment:
#   SIGN_IDENTITY   codesign 用的憑證名稱（`security find-identity -v -p codesigning` 可查），
#                   例如 "Apple Development: Your Name (ABCDE12345)"
#   BUNDLE_ID       固定的 code-signing identifier，例如 com.example.agy-swap（不要在不同次簽章之間更換）
# 選用 / Optional:
#   TEAM_ID         若設定，簽完會檢查 TeamIdentifier 是否等於它
#   INSTALL_DIR     安裝目錄（預設 $HOME/.local/bin）
#
# 簽名要用鑰匙圈裡的私鑰，必須由本人在終端機執行。This needs your signing key; run it yourself in a terminal.
set -euo pipefail
cd "$(dirname "$0")"

: "${SIGN_IDENTITY:?請設定 SIGN_IDENTITY（憑證名稱）/ set SIGN_IDENTITY}"
: "${BUNDLE_ID:?請設定 BUNDLE_ID（固定的 identifier）/ set BUNDLE_ID}"
install_dir="${INSTALL_DIR:-$HOME/.local/bin}"
bin=.build/release/agy-swap
[[ -x $bin ]] || { echo "找不到 $bin，先跑 / not found, run first: swift build -c release"; exit 1; }

codesign --force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" --options runtime "$bin"
info=$(codesign -dv "$bin" 2>&1)
if ! print -r -- "$info" | grep -q "Identifier=$BUNDLE_ID"; then
  echo "簽名的 identifier 不對，沒有安裝 / wrong identifier, not installed:"
  print -r -- "$info" | grep -E 'Identifier|TeamIdentifier'
  exit 1
fi
if [[ -n ${TEAM_ID:-} ]] && ! print -r -- "$info" | grep -q "TeamIdentifier=$TEAM_ID"; then
  echo "簽名的 TeamIdentifier 不是 $TEAM_ID，沒有安裝 / wrong TeamIdentifier, not installed:"
  print -r -- "$info" | grep -E 'Identifier|TeamIdentifier'
  exit 1
fi

# 若目的地已經裝過舊版，簽章憑證必須相同，否則鑰匙圈的授權不會延續。
# If an older build is already installed, the signing certificate must match or the Keychain grant will not carry over.
if [[ -e $install_dir/agy-swap ]]; then
  old_auth=$(codesign -dvvv "$install_dir/agy-swap" 2>&1 | grep -m1 '^Authority=' || true)
  new_auth=$(codesign -dvvv "$bin" 2>&1 | grep -m1 '^Authority=' || true)
  if [[ -n $old_auth && $old_auth != "$new_auth" ]]; then
    echo "簽名憑證跟目前裝的不同（鑰匙圈會不認、跳存取視窗），沒有安裝 / certificate differs from the installed one, not installed:"
    echo "舊 old：$old_auth"
    echo "新 new：$new_auth"
    exit 1
  fi
fi

mkdir -p "$install_dir"
cp "$bin" "$install_dir/.agy-swap.new" && chmod 755 "$install_dir/.agy-swap.new" && mv -f "$install_dir/.agy-swap.new" "$install_dir/agy-swap"
echo "已安裝 installed: $install_dir/agy-swap"
codesign -dv "$install_dir/agy-swap" 2>&1 | grep -E 'Identifier|TeamIdentifier'
