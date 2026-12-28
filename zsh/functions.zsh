# Backup proxy
function backup_proxy() {
    export _OLD_HTTP_PROXY="$http_proxy"
    export _OLD_HTTPS_PROXY="$https_proxy"
    export _OLD_NO_PROXY="$no_proxy"
}

# Unset proxy
function unset_proxy(){
    unset http_proxy
    unset https_proxy
    echo -e "the http_proxy has been reset!"
}

# Set proxy
function set_proxy() {
    # 备份可能存在的历史代理
    [[ -z "$_OLD_HTTP_PROXY" ]] && backup_proxy

    #  只在 ~/.noproxy 存在时设置 no_proxy
    if [[ -f "$HOME/.noproxy" ]]; then
        export no_proxy=$(paste -sd, "$HOME/.noproxy")
    fi

    export http_proxy="http://127.0.0.1:1087"
    export https_proxy=$http_proxy
}

# claude code
function claude() {
  command claude \
    --dangerously-skip-permissions \
    "$@"
}

# codex - 完全跳过权限（对应 claude 的 --dangerously-skip-permissions）
function codex() {
  command codex \
    --dangerously-bypass-approvals-and-sandbox \
    "$@"
}

# 飞连 —— 手动控制：start 启动 service + systemextension 并打开 App，
# stop 退出 App 并停用这两个 daemon。
# 开机不自启：~/Library/LaunchAgents/CorpLink.plist 的 RunAtLoad 已改为 0。
# 两个 daemon 都是 RunAtLoad=0：bootstrap 只会加载；要真正启动还需 kickstart。
function corplink() {
  local uid=$(id -u)
  local -a daemons=(
    com.volcengine.corplink.service
    com.volcengine.corplink.systemextension
  )

  case "$1" in
    start)
      sudo -v || return 1
      # enable 清掉 stop 留下的禁用标记；已加载时 bootstrap 返回 5，忽略即可。
      for l in "${daemons[@]}"; do
        sudo launchctl enable "system/$l"
        sudo launchctl bootstrap system "/Library/LaunchDaemons/$l.plist" 2>/dev/null
        # RunAtLoad=0，bootstrap 只加载；kickstart 才真正启动。
        sudo launchctl kickstart -k "system/$l" || return 1
      done
      # 等 service 在 127.0.0.1 上开始监听，再打开 App。
      local pid listening=0
      for _ in {1..40}; do
        pid=$(pgrep -f '/usr/local/corplink/corplink-service' | head -1)
        if [[ -n "$pid" ]] && \
           [[ "$(netstat -anv -p tcp 2>/dev/null |
                awk -v p="$pid" '$6=="LISTEN" { for (i=1;i<=NF;i++) if ($i==p) n++ } END { print n+0 }')" -gt 0 ]]; then
          listening=1
          break
        fi
        sleep 0.25
      done
      (( listening )) || echo "警告: service 未在 10s 内开始监听，仍将启动 App" >&2
      # App 内置的 gRPC 会读取 http_proxy/https_proxy/grpc_proxy
      # （grpc.enable_http_proxy 默认开启）。从 shell 启动会继承代理，连本地
      # service 时被代理打断，报 7 PERMISSION_DENIED / RST_STREAM；从 Finder/Dock
      # 打开则没有这些变量，所以正常。启动前去掉代理变量，行为与手动打开一致。
      env -u http_proxy -u https_proxy -u all_proxy -u grpc_proxy \
          -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u GRPC_PROXY \
          /usr/bin/open -a CorpLink
      ;;
    stop)
      sudo -v || return 1
      osascript -e 'quit app "CorpLink"' >/dev/null 2>&1 || true
      # 等 App 真正退出，避免它在退出过程中又把 daemon 拉起来。
      for _ in {1..20}; do
        pgrep -qx CorpLink || break
        sleep 0.25
      done
      pkill -x CorpLink 2>/dev/null
      # 先 bootout 再 disable：disable 只拦下一次 bootstrap，不会停掉已加载的 job。
      for l in "${daemons[@]}"; do
        sudo launchctl bootout "system/$l" 2>/dev/null
        sudo launchctl disable "system/$l"
      done
      # App 可能会把登录项 plist 的 RunAtLoad 改回 1，用禁用标记兜底。
      launchctl disable "gui/$uid/CorpLink" 2>/dev/null
      ;;
    status)
      echo "--- app ---"
      pgrep -qx CorpLink && echo "CorpLink 运行中" || echo "CorpLink 未运行"
      for l in "${daemons[@]}"; do
        echo "--- system/$l ---"
        if launchctl print "system/$l" >/dev/null 2>&1; then
          launchctl print "system/$l" | grep -E 'state =|runs =|pid =' | head -3
        else
          echo "(未加载)"
        fi
        launchctl print-disabled system | grep -E "$l" || true
      done
      echo "--- login item ---"
      launchctl print-disabled "gui/$uid" | grep -E 'CorpLink' || true
      plutil -p ~/Library/LaunchAgents/CorpLink.plist 2>/dev/null | grep RunAtLoad || true
      ;;
    *)
      echo "用法: corplink start|stop|status"
      echo "  start  加载并启动 service + systemextension，然后打开 CorpLink"
      echo "  stop   退出 CorpLink，停止并禁用这两个 daemon"
      ;;
  esac
}
