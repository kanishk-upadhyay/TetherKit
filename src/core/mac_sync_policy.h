// 重连时是否需要把设备 MAC 重新同步到 feth 系统侧。
//
// 结论：**重连时永远不重新写 MAC**。
//
// 1. 设备（实测三星 RNDIS）在每次 USB reset 后可能上报一个全新的 MAC。若跟着
//    改 feth 的 MAC，就必须 down/up 系统侧，现有 IPv4 与默认路由随之丢失，
//    随后又要等 DHCP —— 一次短暂断线被放大成几十秒。
// 2. feth 的系统侧 MAC 是**主机侧**标识，DHCP 的 chaddr 用它。保持它不变，
//    租约才能续上；设备侧的 MAC 变了并不要求主机跟着变。
// 3. feth 的 `SIOCSIFLLADDR` 写入与 `getifaddrs()` 读回在真机上会分叉
//    （写入 5a:74… 后 ifconfig 仍报 02:00:…），所以读回值也不能作为判据。
//
// 因此只在**首次创建**网卡时采用设备 MAC；重连时只记录差异，不动接口。
#pragma once

#include <array>
#include <cstdint>

namespace tetherkit::core::detail {

using Mac = std::array<std::uint8_t, 6>;

/// @param adopt_device_mac   配置是否要求采用设备 MAC
/// @param has_device_mac     设备是否汇报了永久地址
/// @param is_reconnect       true 表示复用已有 feth（重连），此时一律不改 MAC
/// @param has_applied_mac    本次运行是否已经成功写入过系统侧 MAC
/// @param applied_mac        上次成功写入的 MAC
/// @param device_mac         设备本次汇报的 MAC
/// @param driver_mac         驱动侧 feth 的 MAC（用于避免两侧相同触发 IPv6 DAD）
/// @param has_driver_mac     驱动侧 MAC 是否读到了
[[nodiscard]] constexpr bool ShouldSyncSystemMac(bool adopt_device_mac, bool has_device_mac,
                                                 bool is_reconnect, bool has_applied_mac,
                                                 const Mac& applied_mac, const Mac& device_mac,
                                                 bool has_driver_mac,
                                                 const Mac& driver_mac) noexcept {
  if (!adopt_device_mac || !has_device_mac) {
    return false;
  }
  // 重连保留现有 MAC：这是保住 DHCP 租约与 IPv4 的关键。
  if (is_reconnect) {
    return false;
  }
  // 设备 MAC 与驱动侧相同会让两侧链路本地地址相同，必须跳过。
  if (has_driver_mac && driver_mac == device_mac) {
    return false;
  }
  // 已经成功同步过这个地址：即使读回值看起来不同，也不要再动接口。
  if (has_applied_mac && applied_mac == device_mac) {
    return false;
  }
  return true;
}

}  // namespace tetherkit::core::detail
