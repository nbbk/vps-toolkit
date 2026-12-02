#!/usr/bin/env bash

SOURCE_MANIFEST="$VMT_BASE_DIR/config/sources.tsv"
EXTENSION_MANIFEST="$VMT_BASE_DIR/config/extensions.tsv"
EXTENSION_DISABLED_FILE="$STATE_DIR/extensions.disabled"

extension_enabled() { ! grep -Fxq "$1" "$EXTENSION_DISABLED_FILE" 2>/dev/null; }
extension_list() {
  local id name _entry risk _default state
  printf '%-12s %-22s %-10s %s\n' "ID" "扩展" "风险" "状态"
  while IFS=$'\t' read -r id name _entry risk _default; do
    [[ "$id" = \#* || -z "$id" ]] && continue
    extension_enabled "$id" && state=enabled || state=disabled
    printf '%-12s %-22s %-10s %s\n' "$id" "$name" "$risk" "$state"
  done <"$EXTENSION_MANIFEST"
}
extension_set() {
  local id="$1" state="$2"
  [[ "$id" =~ ^[a-z0-9_-]+$ ]] || { die "扩展 ID 格式无效"; return; }
  [[ "$state" = enabled || "$state" = disabled ]] || { die "扩展状态无效"; return; }
  awk -F '\t' -v id="$id" '$1==id{found=1} END{exit !found}' "$EXTENSION_MANIFEST" || { die "未知扩展：$id"; return; }
  if [ "$DRY_RUN" = 1 ]; then printf '[DRY-RUN] 将扩展 %s 设为 %s\n' "$id" "$state"; plan_only; return 0; fi
  mkdir -p "$STATE_DIR"; touch "$EXTENSION_DISABLED_FILE"
  if [ "$state" = enabled ]; then sed -i "\|^${id}$|d" "$EXTENSION_DISABLED_FILE"; else grep -Fxq "$id" "$EXTENSION_DISABLED_FILE" || echo "$id" >>"$EXTENSION_DISABLED_FILE"; fi
  ok "扩展 $id 已设为 $state"
}
extension_launch() {
  local id="$1" entry risk
  extension_enabled "$id" || { die "扩展 $id 已禁用"; return; }
  entry="$(awk -F '\t' -v id="$id" '$1==id{print $3}' "$EXTENSION_MANIFEST")"
  risk="$(awk -F '\t' -v id="$id" '$1==id{print $4}' "$EXTENSION_MANIFEST")"
  [[ "$entry" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] && declare -F "$entry" >/dev/null || { die "扩展入口无效：$id"; return; }
  printf '扩展：%s｜风险：%s｜注册表：%s\n' "$id" "$risk" "$EXTENSION_MANIFEST"
  "$entry"
}

source_manifest_show() {
  printf '%-20s %-12s %-10s %s\n' "ID" "策略" "版本/引用" "来源"
  awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ && NF>=5 {printf "%-20s %-12s %-10s %s\n",$1,$4,$3,$2}' "$SOURCE_MANIFEST"
}

source_manifest_lookup() {
  local id="$1"; awk -F '\t' -v id="$id" '!/^#/ && $1==id {print; exit}' "$SOURCE_MANIFEST"
}

external_fetch_id() {
  local id="$1" row url ref policy expected name file actual
  row="$(source_manifest_lookup "$id")"; [ -n "$row" ] || { die "第三方来源未登记：$id"; return 1; }
  IFS=$'\t' read -r _ url ref policy expected name <<<"$row"
  file="$(external_fetch "$url" "$name")" || return
  actual="$(sha256sum "$file" | awk '{print $1}')"
  if [ "$policy" = pinned-sha256 ] && [ "$expected" != "$actual" ]; then die "第三方脚本校验失败：$id"; return 1; fi
  printf '来源编号: %s\n版本/引用: %s\n校验策略: %s\n' "$id" "$ref" "$policy" >&2
  printf '%s' "$file"
}

extension_install_preflight() {
  local transport="$1" filter="$2" description="$3" listeners
  local os="${OS_PRETTY:-未知系统}"
  printf '当前系统：%s｜架构：%s\n' "$os" "$(uname -m)"
  if ! command -v ss >/dev/null || ! listeners="$(ss -H "-ln${transport}p" "$filter")"; then
    warn "无法读取 $description 的监听状态"
  elif [ -n "$listeners" ]; then
    warn "以下服务正在使用 $description，请结合安装模式检查端口冲突："
    printf '%s\n' "$listeners"
  else
    printf '未发现 %s 监听。\n' "$description"
  fi
}

https_assistant_launch() {
  local installer version
  if command -v https >/dev/null 2>&1; then
    if plan_only; then printf '[DRY-RUN] 打开 HTTPS 反向代理助手菜单\n'; return 0; fi
    https
    return
  fi

  version="$(source_manifest_lookup https-assistant | cut -f3)"
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { die "HTTPS 反向代理助手来源版本无效"; return; }
  extension_install_preflight t '( sport = :80 or sport = :443 )' 'TCP 80/443（HTTP-01 和 HTTPS）'
  case "${OS_ID:-}" in
    debian|ubuntu) ;;
    *) die "HTTPS 反向代理助手的一键安装支持 Debian 和 Ubuntu"; return ;;
  esac
  risk_preview "安装 HTTPS 反向代理助手 $version" \
    "在 Debian/Ubuntu 上安装独立的 Caddy 网关与管理服务，需要可用的 80/443 端口" \
    "安装后可通过 https uninstall 卸载" || return 0
  if plan_only; then printf '[DRY-RUN] 安装 HTTPS 反向代理助手 %s\n' "$version"; return 0; fi
  require_root || return
  installer="$(external_fetch_id https-assistant)" || return
  bash "$installer" --repo nbbk/https-deploy-assistant --version "${version#v}" install || return
  ok "安装完成，下次可从此菜单进入，或运行 https"
}

node_extension_install() {
  local id="$1" label="$2" changes="$3" mode="$4" installer row url
  risk_preview "安装${label}" "$changes" "安装选项与后续维护由上游脚本管理" || return 0
  if plan_only; then printf '[DRY-RUN] 安装%s\n' "$label"; return 0; fi
  require_root || return
  [ -t 0 ] || { die "节点安装需要交互终端"; return; }
  installer="$(external_fetch_id "$id")" || return
  if [ "$id" = relay-node ]; then
    row="$(source_manifest_lookup "$id")"
    url="$(cut -f2 <<<"$row")"
    REPO_RAW="${url%/panel-install.sh}" PANEL_MODE="$mode" bash -s <"$installer"
  else
    CORE="$mode" bash -s <"$installer"
  fi
}

relay_panel_install() {
  local mode label
  read -r -p "1. 完整中转面板  2. 仅集中管理  0. 返回 [1] " mode || return 0
  case "${mode:-1}" in
    0) return 0;;
    1|'') mode=1; label="完整中转面板";;
    2) label="集中管理面板";;
    *) die "无效的面板模式"; return;;
  esac
  extension_install_preflight t 'sport = :11111' 'TCP 11111（默认面板端口）'
  if [ "$mode" = 1 ]; then
    extension_install_preflight t '( sport = :80 or sport = :443 )' 'TCP 80/443（常用转发端口，按落地配置）'
  fi
  node_extension_install relay-node "$label" "安装上游面板服务" "$mode"
}

landing_node_install() {
  local mode
  read -r -p "1. Xray  2. sing-box  0. 返回 [1] " mode || return 0
  case "${mode:-1}" in
    0) return 0;;
    1) mode=xray;;
    2) mode=sing-box;;
    *) die "无效的节点核心"; return;;
  esac
  extension_install_preflight t '( sport = :80 or sport = :443 )' 'TCP 80/443（启用 HTTP-01 和 TLS 时的常用端口）'
  if [ "$mode" = sing-box ]; then
    extension_install_preflight u '( sport = :8443 or sport = :8444 )' 'UDP 8443/8444（Hysteria2/TUIC 默认端口）'
  fi
  node_extension_install landing-node "落地节点 $mode" "由安装器交互配置域名、证书和端口" "$mode"
}

extension_deploy_status() {
  local unit state containers pid listeners
  listeners="$(ss -H -lntup 2>/dev/null || true)"
  printf 'HTTPS 助手命令：'
  if command -v https >/dev/null; then printf '已安装\n'; else printf '未找到\n'; fi
  for unit in https-assistant.service https-assistant-caddy.service relay-panel.service; do
    printf '\n%s\n' "$unit"
    if command -v systemctl >/dev/null &&
       state="$(systemctl show "$unit" --property=LoadState,ActiveState,SubState,Result,ExecMainCode,ExecMainStatus,MainPID 2>/dev/null)" &&
       [ -n "$state" ]; then
      printf '%s\n' "$state"
      pid="$(sed -n 's/^MainPID=//p' <<<"$state")"
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
        awk -v pid="$pid" '$0 ~ ("pid=" pid "[,)]") {print $1, $5}' <<<"$listeners"
      fi
    else
      warn "无法读取 systemd 服务状态"
    fi
  done
  printf '\n落地节点容器\n'
  if command -v docker >/dev/null &&
     containers="$(docker ps -a --format '{{.Names}}|{{.State}}|{{.Ports}}' 2>/dev/null)"; then
    awk -F '|' '$1 ~ /^(tiktok-xray|singbox-node)(-[0-9]+)?$/ {print; found=1} END{if (!found) print "未找到受支持的落地节点容器"}' <<<"$containers"
  else
    warn "无法读取 Docker 容器状态"
  fi
}

extensions_menu() {
  while true; do
    ui_header "扩展中心（第三方功能）"
    cat <<'EOF'
1. 甲骨文云工具合集     2. 测试脚本合集
3. LDNMP/建站与面板     4. 重装系统
5. 查看第三方来源清单   6. 查看扩展状态
7. 启用扩展             8. 禁用扩展
9. HTTPS 反向代理助手
10. 中转面板与管理面板  11. 安装落地节点
12. 部署状态与诊断
0. 返回
EOF
    local c id; read -r -p "请选择: " c
    case "$c" in
      1) extension_launch oracle;; 2) extension_launch tests;;
      3) extension_launch web;; 4) extension_launch reinstall;;
      5) source_manifest_show;; 6) extension_list;;
      7) extension_list; read -r -p "扩展 ID: " id; extension_set "$id" enabled;;
      8) extension_list; read -r -p "扩展 ID: " id; extension_set "$id" disabled;;
      9) extension_launch https-assistant;;
      10) extension_launch relay-node;; 11) extension_launch landing-node;;
      12) extension_deploy_status;;
      0) break;; *) warn "无效选择";;
    esac
    submenu_pause
  done
}
