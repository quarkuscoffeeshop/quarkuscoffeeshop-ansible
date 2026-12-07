#!/bin/bash
# =============================================================================
# script/lib/noninteractive.sh
# 既存スクリプト (ocpdeploy.sh / developer-hub.sh / openmetadata.sh / aiagent.sh)
# の対話プロンプトを、droneshop.sh (ラッパー) から非対話で駆動するための共通ヘルパー。
#
# 単体で実行した場合の挙動は従来どおり (read で対話入力)。次の環境変数が
# 設定されているときだけ、プロンプトをスキップする:
#
#   ASSUME_YES=1   yes/no 確認を自動で yes にする (ドメイン確認・LINK作成・削除確認など)
#   各プリセット変数 (SKUPPER_SITE, PIPELINE_APPS 等) が非空ならその値を採用する
# =============================================================================

# _ask_yes VAR "プロンプト"
#   ASSUME_YES=1 なら VAR=yes。それ以外は従来どおり read。
_ask_yes() {
    local __var="$1" __prompt="$2"
    if [ "${ASSUME_YES:-}" = "1" ]; then
        printf -v "$__var" '%s' "yes"
        echo "[ASSUME_YES] ${__prompt}→ yes"
    else
        read -rp "$__prompt" "$__var"
    fi
}

# _ask_preset VAR "プロンプト" "プリセット値"
#   プリセット値が非空ならそれを採用、空かつ ASSUME_YES=1 なら空のまま (入力スキップ)、
#   それ以外は read。
_ask_preset() {
    local __var="$1" __prompt="$2" __preset="${3:-}"
    if [ -n "$__preset" ]; then
        printf -v "$__var" '%s' "$__preset"
        echo "[preset] ${__prompt}→ ${__preset}"
    elif [ "${ASSUME_YES:-}" = "1" ]; then
        printf -v "$__var" '%s' ""
        echo "[ASSUME_YES] ${__prompt}→ (空)"
    else
        read -rp "$__prompt" "$__var"
    fi
}
