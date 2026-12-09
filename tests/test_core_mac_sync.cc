// 重连 MAC 同步决策测试。
//
// 真机现象：写入 feth 的 MAC 能被 DHCP 当作 chaddr，但 getifaddrs 读回的是
// 02:00:00:00:00:00。若按读回值判断，每次重连都会 down/up 系统侧，丢掉仍然
// 有效的 IPv4 与默认路由。这里锁定「以最后一次成功写入为准」的规则。
#include <doctest.h>

#include "mac_sync_policy.h"

using tetherkit::core::detail::Mac;
using tetherkit::core::detail::ShouldSyncSystemMac;

namespace {
constexpr Mac kDevice{0x5a, 0x74, 0x7c, 0x41, 0x57, 0x39};
constexpr Mac kOther{0x5a, 0x74, 0x7c, 0x41, 0x57, 0x40};
constexpr Mac kDriver{0x02, 0x00, 0x00, 0x00, 0x00, 0x00};
}  // namespace

TEST_SUITE("core.mac_sync") {
TEST_CASE("first sync applies the device MAC") {
  CHECK(ShouldSyncSystemMac(true, true, false, Mac{}, kDevice, true, kDriver));
}

TEST_CASE("unchanged device MAC never touches the interface again") {
  // 读回值即使分叉也不影响：applied 与 device 相同即跳过。
  CHECK_FALSE(ShouldSyncSystemMac(true, true, true, kDevice, kDevice, true, kDriver));
}

TEST_CASE("a real MAC change still syncs") {
  CHECK(ShouldSyncSystemMac(true, true, true, kOther, kDevice, true, kDriver));
}

TEST_CASE("driver-side collision and disabled adoption are skipped") {
  CHECK_FALSE(ShouldSyncSystemMac(true, true, false, Mac{}, kDevice, true, kDevice));
  CHECK_FALSE(ShouldSyncSystemMac(false, true, false, Mac{}, kDevice, true, kDriver));
  CHECK_FALSE(ShouldSyncSystemMac(true, false, false, Mac{}, kDevice, true, kDriver));
}

TEST_CASE("unknown driver MAC does not block syncing") {
  CHECK(ShouldSyncSystemMac(true, true, false, Mac{}, kDevice, false, Mac{}));
}
}
