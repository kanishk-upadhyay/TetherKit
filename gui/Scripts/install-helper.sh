#!/usr/bin/env bash
#
# 安装 tetherkit-helper 并注册 LaunchDaemon。**必须以 root 运行。**
#
#   sudo ./gui/Scripts/install-helper.sh
#
# 为什么要这一步：创建 feth 虚拟网卡与打开 /dev/bpf* 都需要 root，而 App 本身
# 以普通用户身份运行。helper 的 root 来自 launchd —— 详见 docs/GUI-ARCHITECTURE.md。
#
# App 里的「安装特权组件」按钮跑的也是本脚本：build-gui.sh 把它连同载荷一起
# 打进 .app 的 Contents/Library/HelperTools/，App 经 AuthorizationExecuteWith-
# Privileges 以 root 执行那份拷贝（SMAppService 路线在源码分发下不可用 ——
# 每台机器编出的 cdhash 不同，代码签名绑定必然对不上，见 docs/GUI-SPIKE.md
# 第 3.3 节）。终端入口保留给无 GUI 的场景和不愿在 App 里输密码的人。
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# 载荷目录按优先级定位：
#   1. TETHERKIT_HELPER_DIR —— 打包 / CI 想指哪就指哪；
#   2. 脚本自己所在目录 —— 打进 .app 载荷目录的那份拷贝走这条：载荷就在旁边；
#   3. 仓库默认产物位置 —— 在仓库里 sudo ./gui/Scripts/install-helper.sh 走这条。
if [[ -n "${TETHERKIT_HELPER_DIR:-}" ]]; then
  SOURCE_DIR="${TETHERKIT_HELPER_DIR}"
elif [[ -f "${SCRIPT_DIR}/com.tetherkit.helper" ]]; then
  SOURCE_DIR="${SCRIPT_DIR}"
else
  SOURCE_DIR="$(cd -- "${SCRIPT_DIR}/../.." && pwd)/dist/TetherKit.app/Contents/Library/HelperTools"
fi

LABEL="com.tetherkit.helper"
TOOLS_DIR="/Library/PrivilegedHelperTools"
INSTALL_PATH="${TOOLS_DIR}/${LABEL}"
PLIST_PATH="/Library/LaunchDaemons/${LABEL}.plist"

log() { printf '\033[32m==>\033[0m %s\n' "$1"; }
die() { printf '\033[31m错误：\033[0m%s\n' "$1" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "需要 root 权限，请用 sudo 运行本脚本"
[[ -f "${SOURCE_DIR}/${LABEL}" ]] || die "找不到 ${SOURCE_DIR}/${LABEL}
  请先构建：./gui/Scripts/build-gui.sh"

# ------------------------------------------------------------------------------
# 先卸载旧的
#
# 顺序很重要：必须先 bootout 再覆盖文件。反过来的话 launchd 还持有旧二进制的
# 引用，覆盖之后下一次拉起的可能仍是旧的，且没有任何提示。
# ------------------------------------------------------------------------------
if launchctl print "system/${LABEL}" >/dev/null 2>&1; then
  log "卸载已注册的旧版本"
  launchctl bootout "system/${LABEL}" 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# 安装文件
# ------------------------------------------------------------------------------
log "安装到 ${INSTALL_PATH}"
mkdir -p "${TOOLS_DIR}"

# 用 cp -a 而不是 install：libtetherkit 的两个软链必须保留成软链。
# install 会把它们各拷成独立的真实文件，之后 @rpath 加载到的是哪一份就说不准了。
cp -a "${SOURCE_DIR}/${LABEL}" "${INSTALL_PATH}"
cp -a "${SOURCE_DIR}"/libtetherkit*.dylib "${TOOLS_DIR}/"
if compgen -G "${SOURCE_DIR}/libusb-*.dylib" >/dev/null; then
  cp -a "${SOURCE_DIR}"/libusb-*.dylib "${TOOLS_DIR}/"
fi

# LaunchDaemon 对权限有硬性要求：属主必须是 root:wheel，且**不能**对组或其他
# 用户可写。不满足时 launchd 会拒绝加载，报的是含糊的 "Service cannot load in
# requested session"。注意只改 TetherKit 自己的文件，不碰同目录下其它软件的文件。
chown root:wheel "${TOOLS_DIR}" "${INSTALL_PATH}" "${TOOLS_DIR}"/libtetherkit*.dylib
chmod 755 "${TOOLS_DIR}"
chmod 544 "${INSTALL_PATH}"
for dylib in "${TOOLS_DIR}"/libtetherkit*.dylib; do
  if [[ -f "${dylib}" && ! -L "${dylib}" ]]; then
    chmod 444 "${dylib}"
  fi
done
if compgen -G "${TOOLS_DIR}/libusb-*.dylib" >/dev/null; then
  chown root:wheel "${TOOLS_DIR}"/libusb-*.dylib
  for dylib in "${TOOLS_DIR}"/libusb-*.dylib; do
    if [[ -f "${dylib}" && ! -L "${dylib}" ]]; then
      chmod 444 "${dylib}"
    fi
  done
fi

log "安装 ${PLIST_PATH}"
cp "${SOURCE_DIR}/${LABEL}.plist" "${PLIST_PATH}"
chown root:wheel "${PLIST_PATH}"
chmod 644 "${PLIST_PATH}"

# ------------------------------------------------------------------------------
# 授权规则
#
# 日常操作（连接 / 断开 / 配网）不该每 5 分钟重新输一次密码。系统内置的
# system.privilege.admin 是 shared=false / timeout=300，做不到这一点；照抄
# 系统自己的 system.preferences 写一条 TetherKit 专用的共享权利：
# 认证一次之后凭据留在 securityd 里，App 重启也仍然有效。
#
# 写失败不算安装失败：App 会自动退回 system.privilege.admin（行为与修复前
# 一致），只是仍会周期性弹框。把失败明说出来，别让用户以为「更新了还在弹」。
# ------------------------------------------------------------------------------
CONTROL_RIGHT="com.tetherkit.control"
log "配置授权规则 ${CONTROL_RIGHT}"
if /usr/bin/security authorizationdb write "${CONTROL_RIGHT}" >/dev/null <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>allow-root</key>
	<true/>
	<key>authenticate-user</key>
	<true/>
	<key>class</key>
	<string>user</string>
	<key>group</key>
	<string>admin</string>
	<key>session-owner</key>
	<false/>
	<key>shared</key>
	<true/>
	<key>timeout</key>
	<integer>2147483647</integer>
	<key>tries</key>
	<integer>10000</integer>
	<key>version</key>
	<integer>0</integer>
</dict>
</plist>
PLIST
then
  log "授权规则已写入（首次连接认证一次，之后不再弹框）"
else
  printf '\033[33m警告：\033[0m无法写入授权规则；连接时仍会周期性要求密码\n' >&2
fi

# ------------------------------------------------------------------------------
# 注册
# ------------------------------------------------------------------------------
log "注册 LaunchDaemon"
# launchctl bootout 是异步的，旧进程刚退出时立即 bootstrap 可能返回
# Operation already in progress / Input/output error；用有界重试等它收尾。
bootstrap_attempts=0
until launchctl bootstrap system "${PLIST_PATH}" 2>/dev/null; do
  bootstrap_attempts=$((bootstrap_attempts + 1))
  if (( bootstrap_attempts >= 20 )); then
    launchctl bootstrap system "${PLIST_PATH}"
    break
  fi
  sleep 0.5
done

# 声明了 MachServices 的服务是**按需**拉起的，注册完不会立刻有进程 ——
# 这是正常的，不要以为失败了。校验方式是看服务是否已登记。
if launchctl print "system/${LABEL}" >/dev/null 2>&1; then
  log "完成。TetherKit.app 会自动检测到它，不需要重启 App。"
else
  die "注册后仍查不到服务，请检查 /var/log/tetherkit-helper.log"
fi

cat <<EOF

已安装：
  ${INSTALL_PATH}
  ${PLIST_PATH}

日志：
  /var/log/tetherkit-helper.log

卸载：
  sudo "${SOURCE_DIR}/uninstall-helper.sh"
EOF
