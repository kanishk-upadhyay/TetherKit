// 重连时是否需要把设备 MAC 重新同步到 feth 系统侧。
//
// 为什么不能靠 QueryMacAddress() 判断：feth 的 `SIOCSIFLLADDR` 写入与
// `getifaddrs()` 读回的 AF_LINK 地址在真机上会分叉（实测写入 5a:74:… 后
// ifconfig/getifaddrs 仍报 02:00:00:00:00:00，但 DHCP 的 chaddr 用的是写入值）。
// 若拿读回值比较，就永远「不相等」，每次重连都 down/up 系统侧 —— 而这一步会
// 连带丢掉仍然有效的 IPv4 地址与默认路由。
//
// 因此判断依据改为「本次运行最后一次成功写入的 MAC」，读回值只用于日志。
#pragma once

#include <array>
#include <cstdint>

namespace tetherkit::core::detail {

using Mac = std::array<std::uint8_t, 6>;

/// @param adopt_device_mac   配置是否要求采用设备 MAC
/// @param has_device_mac     设备是否汇报了永久地址
/// @param has_applied_mac    本次运行是否已经成功写入过系统侧 MAC
/// @param applied_mac        上次成功写入的 MAC
/// @param device_mac         设备本次汇报的 MAC
/// @param driver_mac         驱动侧 feth 的 MAC（用于避免两侧相同触发 IPv6 DAD）
/// @param has_driver_mac     驱动侧 MAC 是否读到了
[[nodiscard]] constexpr bool ShouldSyncSystemMac(bool adopt_device_mac, bool has_device_mac,
                                                 bool has_applied_mac, const Mac& applied_mac,
                                                 const Mac& device_mac, bool has_driver_mac,
                                                 const Mac& driver_mac) noexcept {
  if (!adopt_device_mac || !has_device_mac) {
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
