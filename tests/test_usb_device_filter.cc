// 设备枚举筛选策略测试：序列号优先，缺失时退回 VID:PID。
#include <doctest.h>

#include "device_filter_policy.h"

using tetherkit::usb::detail::MatchesDeviceFilter;

TEST_SUITE("usb.device_filter") {
TEST_CASE("vendor and product narrow the search") {
  CHECK(MatchesDeviceFilter(0x18d1, 0x4ee4, "SER", 0x18d1, 0x4ee4, ""));
  CHECK_FALSE(MatchesDeviceFilter(0x18d1, 0x4ee4, "SER", 0x05ac, 0, ""));
  CHECK_FALSE(MatchesDeviceFilter(0x18d1, 0x4ee4, "SER", 0, 0x1234, ""));
}

TEST_CASE("serial number pins one device among identical VID:PID") {
  CHECK(MatchesDeviceFilter(0x18d1, 0x4ee4, "AAA", 0x18d1, 0x4ee4, "AAA"));
  CHECK_FALSE(MatchesDeviceFilter(0x18d1, 0x4ee4, "BBB", 0x18d1, 0x4ee4, "AAA"));
}

TEST_CASE("missing serial falls back to VID:PID") {
  CHECK(MatchesDeviceFilter(0x18d1, 0x4ee4, "", 0x18d1, 0x4ee4, ""));
  // 设备没有序列号但过滤器要求一个：不能匹配，避免接到错误设备。
  CHECK_FALSE(MatchesDeviceFilter(0x18d1, 0x4ee4, "", 0x18d1, 0x4ee4, "AAA"));
}
}
