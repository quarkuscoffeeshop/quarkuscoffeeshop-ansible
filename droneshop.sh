#!/usr/bin/env bash
# =============================================================================
# droneshop.sh — quarkusdroneshop 4 クラスタ (A / B / C / DH) 一括運用ラッパー
#
#   ./droneshop.sh up         [opts]      構築 (ミドルウェア → Skupper → CI/CD → データプロダクト → RHDH …)
#   ./droneshop.sh down       [opts]      撤去 (up の逆順。破壊的: --yes か確認入力が必要)
#   ./droneshop.sh redeploy   [target]    再デプロイ (apps | dataproducts | skupper | rhdh | all)
#   ./droneshop.sh stop       [opts]      アプリを replicas=0 に (クラスタ/オペレーターは残す)
#   ./droneshop.sh start      [opts]      stop したアプリを元の replicas に戻す
#   ./droneshop.sh status     [opts]      各クラスタの状態確認
#   ./droneshop.sh login      [opts]      各クラスタへ oc login (サイト別 kubeconfig に保存)
#   ./droneshop.sh doctor                 前提ツール・設定・ログイン状態の点検
#   ./droneshop.sh stages                 ステージ一覧
#
# 共通オプション:
#   --site A,B,C,DH     対象サイトを絞る           (既定: clusters.env の SITES)
#   --only s1,s2        指定ステージだけ実行
#   --skip s1,s2        指定ステージを飛ばす
#   --from stage        指定ステージから再開 (失敗後の再実行用)
#   --apps web,counter  redeploy apps の対象アプリを絞る
#   -n, --dry-run       実行せず、何をどのクラスタで実行するかだけ表示
#   -y, --yes           down の確認を省略
#   --config FILE       設定ファイル (既定: ./clusters.env)
#
# 仕組み:
#   - サイトごとに別 kubeconfig (.droneshop/kubeconfig-<SITE>) を使うので、
#     `oc login` で他クラスタのログインを上書きしない。
#   - 実処理は既存の script/*.sh。確認プロンプトは ASSUME_YES=1 等の環境変数で
#     スキップする (script/lib/noninteractive.sh)。スクリプト単体実行は従来どおり対話式。
#   - 各ステージのログは .droneshop/logs/ に保存。
# =============================================================================
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$ROOT_DIR/script"
STATE_DIR="${DRONESHOP_STATE_DIR:-$ROOT_DIR/.droneshop}"
LOG_DIR="$STATE_DIR/logs"
CONFIG_FILE="${DRONESHOP_CONFIG:-$ROOT_DIR/clusters.env}"

DEMO_NS="quarkusdroneshop-demo"
CICD_NS="quarkusdroneshop-cicd"
RHDH_NS="quarkusdroneshop-rhdh"
ALL_SITES="A B C DH"

RED=$'\033[31m'; GREEN=$'\033[32m'; BLUE=$'\033[34m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'

say()  { printf '%s\n' "${BLUE}$*${RESET}"; }
ok()   { printf '%s\n' "${GREEN}$*${RESET}"; }
warn() { printf '%s\n' "${YELLOW}$*${RESET}" >&2; }
die()  { printf '%s\n' "${RED}ERROR: $*${RESET}" >&2; exit 1; }

# ----------------------------------------------------------------------------
# 引数
# ----------------------------------------------------------------------------
DRY_RUN=0; YES=0
OPT_SITES=""; OPT_ONLY=""; OPT_SKIP=""; OPT_FROM=""; OPT_APPS=""
POSITIONAL=""

usage() { sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

CMD="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do
    case "$1" in
        --site)    OPT_SITES="$(echo "${2:-}" | tr ',' ' ' | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
        --only)    OPT_ONLY="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --skip)    OPT_SKIP="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --from)    OPT_FROM="${2:-}"; shift 2 ;;
        --apps)    OPT_APPS="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --config)  CONFIG_FILE="${2:-}"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -y|--yes)  YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*)        die "不明なオプション: $1 (--help 参照)" ;;
        *)         POSITIONAL="$POSITIONAL $1"; shift ;;
    esac
done
POSITIONAL="${POSITIONAL# }"

# ----------------------------------------------------------------------------
# 設定読み込み (clusters.env)
# ----------------------------------------------------------------------------
if [ -f "$CONFIG_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
    set +a
fi
: "${SITES:=A B C DH}"
: "${APPS_A:=web counter}"
: "${APPS_B:=qdca10 qdca10pro inventory}"
: "${APPS_C:=homeofficebackend homeoffice-ui}"
: "${APPS_DH:=}"
: "${KEYCLOAK_SITES:=A B C DH}"
: "${ENABLE_AIAGENT:=0}"

# ----------------------------------------------------------------------------
# サイト関連ヘルパー
# ----------------------------------------------------------------------------
valid_site() { case "$1" in A|B|C|DH) return 0 ;; *) return 1 ;; esac; }
site_cfg()   { local v="SITE_${1}_${2}"; echo "${!v:-}"; }
site_kc()    { echo "$STATE_DIR/kubeconfig-$1"; }
site_lower() { case "$1" in A) echo asite ;; B) echo bsite ;; C) echo csite ;; DH) echo dhsite ;; esac; }
site_apps()  {
    local v="APPS_$1" base a out=""
    base="${!v:-}"
    if [ -n "$OPT_APPS" ]; then
        for a in $OPT_APPS; do
            case " $base " in *" $a "*) out="$out $a" ;; esac
        done
        echo "${out# }"
    else
        echo "$base"
    fi
}
site_domain() { # https://api.<domain>:6443 -> <domain>
    local api; api="$(site_cfg "$1" API)"
    api="${api#https://api.}"; api="${api%%:*}"; api="${api%/}"
    echo "$api"
}
in_list() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

selected_sites() {
    local s out=""
    for s in $ALL_SITES; do
        in_list "$s" "$SITES" || continue
        if [ -n "$OPT_SITES" ]; then in_list "$s" "$OPT_SITES" || continue; fi
        out="$out $s"
    done
    echo "${out# }"
}

# サイト指定を展開: ALL | KC | A,B,C 形式
expand_spec() {
    local spec="$1" sel s out=""
    sel="$(selected_sites)"
    case "$spec" in
        ALL) echo "$sel"; return ;;
        KC)  spec="$(echo "$KEYCLOAK_SITES" | tr ' ' ',')" ;;
    esac
    for s in $(echo "$spec" | tr ',' ' '); do
        in_list "$s" "$sel" && out="$out $s"
    done
    echo "${out# }"
}

# サイトのクラスタで任意コマンドを実行 (ASSUME_YES=1 で既存スクリプトの確認をスキップ)
in_site() {
    local site="$1"; shift
    if [ "$DRY_RUN" = 1 ]; then
        printf '%s\n' "  [dry-run] ($site) $*"
        return 0
    fi
    env KUBECONFIG="$(site_kc "$site")" ASSUME_YES=1 "$@"
}
# 読み取り専用の問い合わせ (dry-run でも実行する)
oc_site() { local site="$1"; shift; KUBECONFIG="$(site_kc "$site")" oc "$@"; }

# ----------------------------------------------------------------------------
# login
# ----------------------------------------------------------------------------
site_login() {
    local site="$1" api kc token user pass
    api="$(site_cfg "$site" API)"
    [ -n "$api" ] || { echo "SITE_${site}_API が未設定です (${CONFIG_FILE})" >&2; return 1; }
    kc="$(site_kc "$site")"

    if [ "$DRY_RUN" = 1 ]; then
        echo "  [dry-run] ($site) oc login ${api} → ${kc}"
        return 0
    fi

    mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
    if KUBECONFIG="$kc" oc whoami &>/dev/null \
       && KUBECONFIG="$kc" oc whoami --show-server 2>/dev/null | grep -qF "${api%/}"; then
        ok "  $site: ログイン済み ($(KUBECONFIG="$kc" oc whoami)@${api})"
        return 0
    fi

    token="$(site_cfg "$site" TOKEN)"; user="$(site_cfg "$site" USER)"; pass="$(site_cfg "$site" PASSWORD)"
    ( umask 077; : > "$kc" )
    if [ -n "$token" ]; then
        KUBECONFIG="$kc" oc login --server="$api" --token="$token" --insecure-skip-tls-verify=true >/dev/null
    elif [ -n "$user" ] && [ -n "$pass" ]; then
        KUBECONFIG="$kc" oc login "$api" -u "$user" -p "$pass" --insecure-skip-tls-verify=true >/dev/null
    else
        echo "SITE_${site}_TOKEN か SITE_${site}_USER/SITE_${site}_PASSWORD を設定してください" >&2
        return 1
    fi || { echo "$site: oc login に失敗 (トークン期限切れの可能性)" >&2; return 1; }
    ok "  $site: ログイン成功 ($(KUBECONFIG="$kc" oc whoami))"
}

# ----------------------------------------------------------------------------
# クロスサイト値 (dataproducts sync-cross-site 用)
# ----------------------------------------------------------------------------
apicurio_url_of() {
    local site="$1" host
    host="$(oc_site "$site" get route -n "$DEMO_NS" -o json 2>/dev/null \
        | jq -r '[.items[] | select(.metadata.name | test("apicurio")) | .spec.host] | first // empty' 2>/dev/null)"
    [ -n "$host" ] && echo "http://$host"
}
kafka_external_of() {
    oc_site "$1" get kafka shop-cluster -n "$DEMO_NS" -o json 2>/dev/null \
        | jq -r '[.status.listeners[]? | select(.name=="external") | .bootstrapServers] | first // empty' 2>/dev/null
}
export_cross_site_env() {
    [ "$DRY_RUN" = 1 ] && return 0
    if [ -z "${ASITE_APICURIO_REGISTRY_URL:-}" ] && [ -f "$(site_kc A)" ]; then
        ASITE_APICURIO_REGISTRY_URL="$(apicurio_url_of A || true)"
    fi
    if [ -z "${ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS:-}" ] && [ -f "$(site_kc A)" ]; then
        ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS="$(kafka_external_of A || true)"
    fi
    if [ -z "${BSITE_APICURIO_REGISTRY_URL:-}" ] && [ -f "$(site_kc B)" ]; then
        BSITE_APICURIO_REGISTRY_URL="$(apicurio_url_of B || true)"
    fi
    export ASITE_APICURIO_REGISTRY_URL="${ASITE_APICURIO_REGISTRY_URL:-}" \
           ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS="${ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS:-}" \
           BSITE_APICURIO_REGISTRY_URL="${BSITE_APICURIO_REGISTRY_URL:-}"
    [ -n "$ASITE_APICURIO_REGISTRY_URL" ] || warn "  ASITE_APICURIO_REGISTRY_URL を自動取得できませんでした (clusters.env で指定可)"
}

# ----------------------------------------------------------------------------
# ステージ実装: do_stage <stage> <site>
# ----------------------------------------------------------------------------
ensure_source_env() {
    [ -f "$ROOT_DIR/source.env" ] && return 0
    [ "$DRY_RUN" = 1 ] && return 0
    warn "  source.env が無いため既定値で作成します"
    cat > "$ROOT_DIR/source.env" <<'EOF'
ACM_WORKLOADS=n
AMQ_STREAMS=y
CONFIGURE_POSTGRES=y
HELM_DEPLOYMENT=n
DELETE_DEPLOYMENT=false
DEBUG=-v
EOF
}

do_stage() {
    local stage="$1" site="$2" apps lower
    lower="$(site_lower "$site")"
    case "$stage" in
        # ---------------- up ----------------
        login)         site_login "$site" ;;
        rhdh-setup)    in_site "$site" "$SCRIPTS/developer-hub.sh" setup ;;
        keycloak)
            if [ "$DRY_RUN" != 1 ] && oc_site "$site" get secret keycloak-initial-admin -n keycloak &>/dev/null; then
                ok "  $site: Keycloak は構築済み。スキップ"
            else
                in_site "$site" "$SCRIPTS/developer-hub.sh" keycloak
            fi ;;
        platform)
            ensure_source_env
            in_site "$site" "$SCRIPTS/ocpdeploy.sh" setup ;;
        skupper-issue) in_site "$site" env SKUPPER_SITE="$site" SKUPPER_PHASE=issue "$SCRIPTS/ocpdeploy.sh" skupper deploy ;;
        skupper-link)  in_site "$site" env SKUPPER_SITE="$site" SKUPPER_PHASE=link  "$SCRIPTS/ocpdeploy.sh" skupper deploy ;;
        skupper-dh)    in_site "$site" env SKUPPER_SITE=DH SKUPPER_NAMESPACE="$RHDH_NS" "$SCRIPTS/ocpdeploy.sh" skupper deploy ;;
        cicd)
            apps="$(site_apps "$site")"
            if [ -z "$apps" ]; then warn "  $site: 対象アプリなし。スキップ"; return 0; fi
            in_site "$site" "$SCRIPTS/ocpdeploy.sh" pipeline config || return 1
            in_site "$site" env PIPELINE_APPS="$apps" "$SCRIPTS/ocpdeploy.sh" pipeline deploy ;;
        dataproducts)
            export_cross_site_env
            in_site "$site" "$SCRIPTS/ocpdeploy.sh" dataproducts deploy --site "$lower" ;;
        rhdh-deploy)
            if [ -z "${GITHUB_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
                GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"; export GITHUB_TOKEN
            fi
            [ -n "${GITHUB_TOKEN:-}" ] || warn "  GITHUB_TOKEN 未設定: deploy 中に入力を求められます"
            if [ "$DRY_RUN" = 1 ] || ! oc_site "$site" get istag rhdh-hub-custom:latest -n "$RHDH_NS" &>/dev/null; then
                say "  カスタム RHDH イメージが無いためビルドします (時間がかかります)"
                in_site "$site" "$SCRIPTS/developer-hub.sh" customimage || return 1
            fi
            in_site "$site" "$SCRIPTS/developer-hub.sh" deploy || return 1
            rhdh_system_token "$site" ;;
        openmetadata)  in_site "$site" "$SCRIPTS/openmetadata.sh" deploy ;;
        aiagent)
            if [ "$ENABLE_AIAGENT" != 1 ]; then warn "  ENABLE_AIAGENT!=1 のためスキップ"; return 0; fi
            in_site "$site" "$SCRIPTS/aiagent.sh" setup || return 1
            in_site "$site" "$SCRIPTS/aiagent.sh" deploy ;;
        # ---------------- redeploy ----------------
        skupper-retoken)
            if [ "$site" = DH ]; then
                in_site "$site" env SKUPPER_SITE=DH SKUPPER_NAMESPACE="$RHDH_NS" "$SCRIPTS/ocpdeploy.sh" skupper retoken
            else
                in_site "$site" env SKUPPER_SITE="$site" "$SCRIPTS/ocpdeploy.sh" skupper retoken
            fi ;;
        rhdh-update)   in_site "$site" "$SCRIPTS/developer-hub.sh" update-plugin ;;
        # ---------------- down ----------------
        aiagent-down)       in_site "$site" "$SCRIPTS/aiagent.sh" cleanup ;;
        openmetadata-down)  in_site "$site" "$SCRIPTS/openmetadata.sh" cleanup ;;
        rhdh-down)          in_site "$site" "$SCRIPTS/developer-hub.sh" cleanup ;;
        dataproducts-down)  in_site "$site" "$SCRIPTS/ocpdeploy.sh" dataproducts cleanup ;;
        cicd-down)          in_site "$site" "$SCRIPTS/ocpdeploy.sh" pipeline cleanup ;;
        skupper-down)
            if [ "$site" = DH ]; then
                in_site "$site" oc project "$RHDH_NS" || true
                in_site "$site" env SKUPPER_NAMESPACE="$RHDH_NS" "$SCRIPTS/ocpdeploy.sh" skupper cleanup
            else
                in_site "$site" oc project "$DEMO_NS" || true
                in_site "$site" "$SCRIPTS/ocpdeploy.sh" skupper cleanup
            fi ;;
        platform-down)      in_site "$site" "$SCRIPTS/ocpdeploy.sh" cleanup ;;
        # ---------------- stop / start ----------------
        stop)  scale_apps "$site" stop ;;
        start) scale_apps "$site" start ;;
        *) echo "未知のステージ: $stage" >&2; return 1 ;;
    esac
}

# RHDH が参照する A/B/C の SA トークンを更新 (developer-hub.sh system-token をサイト別 kubeconfig で実行)
rhdh_system_token() {
    local dh="$1" s extra=""
    for s in A B C; do
        in_list "$s" "$(selected_sites)" || continue
        [ -n "$(site_cfg "$s" API)" ] || continue
        extra="$extra SITE_KUBECONFIG_$s=$(site_kc "$s") SITE_DOMAIN_$s=$(site_domain "$s")"
    done
    if [ -z "$extra" ]; then warn "  A/B/C が対象外のため system-token をスキップ"; return 0; fi
    # shellcheck disable=SC2086
    in_site "$dh" env $extra "$SCRIPTS/developer-hub.sh" system-token
}

# アプリ名 → Deployment 名
deploy_name_of() { case "$1" in homeofficebackend) echo homeoffice-backend ;; *) echo "$1" ;; esac; }

scale_apps() {
    local site="$1" action="$2" ns names app d replicas
    if [ "$site" = DH ]; then ns="$RHDH_NS"; names="backstage-developer-hub"
    else
        ns="$DEMO_NS"; names=""
        for app in $(site_apps "$site"); do names="$names $(deploy_name_of "$app")"; done
    fi
    for d in $names; do
        if [ "$DRY_RUN" = 1 ]; then echo "  [dry-run] ($site) $action deployment/$d -n $ns"; continue; fi
        oc_site "$site" get deployment "$d" -n "$ns" &>/dev/null || { warn "  $site: deployment/$d なし"; continue; }
        if [ "$action" = stop ]; then
            replicas="$(oc_site "$site" get deployment "$d" -n "$ns" -o jsonpath='{.spec.replicas}')"
            if [ "${replicas:-0}" -gt 0 ]; then
                oc_site "$site" annotate deployment "$d" -n "$ns" "droneshop.io/stopped-replicas=$replicas" --overwrite >/dev/null
                oc_site "$site" scale deployment "$d" -n "$ns" --replicas=0
            else
                echo "  $site: $d は既に 0"
            fi
        else
            replicas="$(oc_site "$site" get deployment "$d" -n "$ns" -o jsonpath='{.metadata.annotations.droneshop\.io/stopped-replicas}')"
            if [ -n "$replicas" ]; then
                oc_site "$site" scale deployment "$d" -n "$ns" --replicas="$replicas"
                oc_site "$site" annotate deployment "$d" -n "$ns" droneshop.io/stopped-replicas- >/dev/null
            else
                echo "  $site: $d は stop されていません (スキップ)"
            fi
        fi
    done
}

# ----------------------------------------------------------------------------
# 実行計画: "stage:サイト指定" の並び。ALL=対象全サイト / KC=KEYCLOAK_SITES
# ----------------------------------------------------------------------------
PLAN_UP="login:ALL rhdh-setup:DH keycloak:KC platform:A,B,C skupper-issue:A,B,C skupper-link:A,B,C skupper-dh:DH cicd:A,B,C dataproducts:A,B,C rhdh-deploy:DH openmetadata:DH aiagent:DH"
PLAN_DOWN="aiagent-down:DH openmetadata-down:DH rhdh-down:DH dataproducts-down:A,B,C cicd-down:A,B,C skupper-down:DH,A,B,C platform-down:A,B,C"
PLAN_STOP="stop:ALL"
PLAN_START="start:ALL"

stage_names() { local e; for e in $1; do echo -n "${e%%:*} "; done; echo; }

run_plan() {
    local plan="$1" entry stage spec sites site rc log started=0 ts
    ts="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$LOG_DIR"

    if [ -n "$OPT_FROM" ] && ! in_list "$OPT_FROM" "$(stage_names "$plan")"; then
        die "--from に指定したステージ '$OPT_FROM' はこの計画にありません: $(stage_names "$plan")"
    fi
    [ -n "$OPT_FROM" ] || started=1

    for entry in $plan; do
        stage="${entry%%:*}"; spec="${entry#*:}"
        [ "$started" = 0 ] && [ "$stage" = "$OPT_FROM" ] && started=1
        [ "$started" = 1 ] || continue
        if [ -n "$OPT_ONLY" ] && ! in_list "$stage" "$OPT_ONLY"; then continue; fi
        if [ -n "$OPT_SKIP" ] && in_list "$stage" "$OPT_SKIP"; then continue; fi

        sites="$(expand_spec "$spec")"
        [ -n "$sites" ] || continue

        for site in $sites; do
            say "━━ [$stage] site=$site ━━"
            log="$LOG_DIR/$ts-$stage-$site.log"
            if [ "$DRY_RUN" = 1 ]; then
                do_stage "$stage" "$site"; rc=$?
            else
                ( do_stage "$stage" "$site" ) 2>&1 | tee "$log"
                rc=${PIPESTATUS[0]}
            fi
            if [ "$rc" -ne 0 ]; then
                echo
                warn "✗ ステージ '$stage' (site=$site) が失敗しました (exit $rc)"
                [ "$DRY_RUN" = 1 ] || warn "  ログ: $log"
                warn "  原因を解消後、ここから再開できます:"
                warn "    ./droneshop.sh $CMD --from $stage${OPT_SITES:+ --site $(echo "$OPT_SITES" | tr ' ' ',')}"
                exit "$rc"
            fi
        done
    done
    ok "完了: $CMD"
}

# ----------------------------------------------------------------------------
# status
# ----------------------------------------------------------------------------
cmd_status() {
    local site sites; sites="$(selected_sites)"
    for site in $sites; do
        echo; say "━━ site=$site ($(site_cfg "$site" API)) ━━"
        if ! oc_site "$site" whoami &>/dev/null; then warn "  未ログイン (./droneshop.sh login --site $site)"; continue; fi
        if [ "$site" = DH ]; then
            echo "[RHDH]";        oc_site "$site" get deploy -n "$RHDH_NS" 2>&1 | sed 's/^/  /'
            echo "[OpenMetadata]"; oc_site "$site" get pods -n openmetadata --no-headers 2>/dev/null | awk '{print "  "$1" "$3}' | head -15
            echo "[Skupper]";     KUBECONFIG="$(site_kc DH)" skupper link status -n "$RHDH_NS" 2>&1 | sed 's/^/  /'
        else
            echo "[Apps]";        oc_site "$site" get deploy -n "$DEMO_NS" 2>&1 | sed 's/^/  /'
            echo "[Kafka]";       oc_site "$site" get kafka,kafkamirrormaker2 -n "$DEMO_NS" 2>&1 | sed 's/^/  /'
            echo "[Flink]";       oc_site "$site" get flinkdeployment -n "$DEMO_NS" 2>&1 | sed 's/^/  /'
            echo "[Pipelines]";   oc_site "$site" get pipelinerun -n "$CICD_NS" --sort-by=.metadata.creationTimestamp 2>&1 | tail -5 | sed 's/^/  /'
            echo "[Skupper]";     KUBECONFIG="$(site_kc "$site")" skupper link status -n "$DEMO_NS" 2>&1 | sed 's/^/  /'
            echo "[Not Running]"; oc_site "$site" get pods -n "$DEMO_NS" --no-headers 2>/dev/null \
                                    | awk '$3!="Running" && $3!="Completed" {print "  "$1" "$3}' | head -15
        fi
    done
}

# ----------------------------------------------------------------------------
# doctor
# ----------------------------------------------------------------------------
cmd_doctor() {
    local t miss=0 site
    say "前提ツール"
    for t in oc skupper podman helm kustomize tkn figlet jq python3 curl; do
        if command -v "$t" >/dev/null 2>&1; then echo "  ✓ $t"; else echo "  ✗ $t  (未インストール)"; miss=1; fi
    done
    command -v gh >/dev/null 2>&1 && echo "  ✓ gh (GITHUB_TOKEN 自動取得に利用)" || echo "  - gh なし (GITHUB_TOKEN は clusters.env か入力)"
    if command -v podman >/dev/null 2>&1; then
        podman info >/dev/null 2>&1 && echo "  ✓ podman が応答" || { echo "  ✗ podman machine が起動していません (podman machine start)"; miss=1; }
    fi
    echo; say "設定: $CONFIG_FILE"
    [ -f "$CONFIG_FILE" ] && echo "  ✓ あり" || { echo "  ✗ なし → cp clusters.env.example clusters.env して編集"; miss=1; }
    echo; say "クラスタ"
    for site in $(selected_sites); do
        printf '  %-3s api=%s auth=%s ' "$site" "$( [ -n "$(site_cfg "$site" API)" ] && echo set || echo MISSING)" \
            "$( { [ -n "$(site_cfg "$site" TOKEN)" ] && echo token; } || { [ -n "$(site_cfg "$site" USER)" ] && echo user/pass; } || echo MISSING)"
        if oc_site "$site" whoami &>/dev/null; then echo "login=OK($(oc_site "$site" whoami))"; else echo "login=NO"; fi
    done
    echo; say "リポジトリ構成 (相対パス依存)"
    for t in ../tekton-pipelines ../datamesh-dataproducts ../developerhub-skeleton ../datamesh-ai-agent-platform; do
        [ -d "$ROOT_DIR/$t" ] && echo "  ✓ $t" || { echo "  ✗ $t (clone が必要)"; miss=1; }
    done
    return $miss
}

cmd_stages() {
    echo "up:       $(stage_names "$PLAN_UP")"
    echo "down:     $(stage_names "$PLAN_DOWN")"
    echo "redeploy: apps=cicd / dataproducts=dataproducts / skupper=skupper-retoken / rhdh=rhdh-update"
}

# ----------------------------------------------------------------------------
# ディスパッチ
# ----------------------------------------------------------------------------
if [ -n "$OPT_SITES" ]; then
    for s in $OPT_SITES; do valid_site "$s" || die "不正なサイト名: $s (A,B,C,DH)"; done
fi

confirm_down() {
    if [ "$YES" = 1 ] || [ "$DRY_RUN" = 1 ]; then return 0; fi
    local site
    warn "以下のクラスタのリソースを削除します:"
    for site in $(selected_sites); do warn "  $site  $(site_cfg "$site" API)"; done
    local ans
    read -rp "本当に実行しますか？ (yes/no): " ans
    [ "$ans" = yes ] || die "中断しました"
}

# login ステージを除外しても kubeconfig が無いと失敗するため、実行系コマンドは常に先にログイン確認する
ensure_logins() {
    local site
    [ "$DRY_RUN" = 1 ] && return 0
    for site in $(selected_sites); do
        oc_site "$site" whoami &>/dev/null || site_login "$site" || die "$site にログインできません"
    done
}

case "$CMD" in
    up)
        say "droneshop up  sites=[$(selected_sites)]$([ "$DRY_RUN" = 1 ] && echo ' (dry-run)')"
        ensure_logins
        run_plan "$PLAN_UP" ;;
    down)
        confirm_down; ensure_logins
        CMD=down; run_plan "$PLAN_DOWN" ;;
    stop)    ensure_logins; run_plan "$PLAN_STOP" ;;
    start)   ensure_logins; run_plan "$PLAN_START" ;;
    redeploy)
        ensure_logins
        case "${POSITIONAL:-apps}" in
            apps)         run_plan "cicd:A,B,C" ;;
            dataproducts) run_plan "dataproducts:A,B,C" ;;
            skupper)      run_plan "skupper-retoken:A,B,C,DH" ;;
            rhdh)         run_plan "rhdh-update:DH" ;;
            all)          run_plan "skupper-retoken:A,B,C,DH cicd:A,B,C dataproducts:A,B,C rhdh-update:DH" ;;
            *) die "redeploy の対象は apps|dataproducts|skupper|rhdh|all です" ;;
        esac ;;
    status)  ensure_logins; cmd_status ;;
    login)
        for s in $(selected_sites); do site_login "$s" || exit 1; done ;;
    doctor)  cmd_doctor ;;
    stages)  cmd_stages ;;
    ""|-h|--help|help) usage ;;
    *) die "不明なコマンド: $CMD (./droneshop.sh --help)" ;;
esac
