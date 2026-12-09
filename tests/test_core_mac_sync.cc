// 重连 MAC 同步决策测试。
//
// 真机现象：三星 RNDIS 设备每次 USB reset 都会上报新 MAC；而 feth 的
// SIOCSIFLLADDR 写入值与 getifaddrs 读回值还会分叉。若重连时跟着改 MAC，
// down/up 会丢掉仍有效的 IPv4 与默认路由。这里锁定两条规则：
//   * 首次创建网卡时采用设备 MAC；
//   * 重连永远保留现有 MAC，只记录差异。
#include <doctest.h>

#include "mac_sync_policy.h"

using tetherkit::core::detail::Mac;
using tetherkit::core::detail::ShouldSyncSystemMac;

namespace {
constexpr Mac kDevice{0x5a, 0x74, 0x7c, 0x41, 0x57, 0x39};
constexpr Mac kNewDevice{0xba, 0x18, 0x68, 0x07, 0xd5, 0x0e};
constexpr Mac kDriver{0x02, 0x00, 0x00, 0x00, 0x00, 0x00};
}  // namespace

TEST_SUITE("core.mac_sync") {
TEST_CASE("first creation adopts the device MAC") {
  CHECK(ShouldSyncSystemMac(true, true, /*is_reconnect=*/false, false, Mac{}, kDevice, true,
                            kDriver));
}

TEST_CASE("reconnect never rewrites the MAC") {
  // 设备 MAC 变了也不改 —— 保住 DHCP chaddr 才能续上租约。
  CHECK_FALSE(ShouldSyncSystemMac(true, true, /*is_reconnect=*/true, true, kDevice, kNewDevice,
                                  true, kDriver));
  CHECK_FALSE(ShouldSyncSystemMac(true, true, /*is_reconnect=*/true, true, kDevice, kDevice, true,
                                  kDriver));
}

TEST_CASE("driver-side collision and disabled adoption are skipped") {
  CHECK_FALSE(ShouldSyncSystemMac(true, true, false, false, Mac{}, kDevice, true, kDevice));
  CHECK_FALSE(ShouldSyncSystemMac(false, true, false, false, Mac{}, kDevice, true, kDriver));
  CHECK_FALSE(ShouldSyncSystemMac(true, false, false, false, Mac{}, kDevice, true, kDriver));
}

TEST_CASE("unknown driver MAC does not block the first sync") {
  CHECK(ShouldSyncSystemMac(true, true, false, false, Mac{}, kDevice, false, Mac{}));
}
}
