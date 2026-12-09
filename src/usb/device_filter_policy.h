// 枚举阶段的设备筛选策略。
//
// 重连时只按 VID:PID 匹配，会在两台同型号手机/网卡同时插着时重连到错误的
// 那台。有序列号时优先按序列号锁定设备；没有序列号才退回 VID:PID。
#pragma once

#include <cstdint>
#include <string_view>

namespace tetherkit::usb::detail {

[[nodiscard]] constexpr bool MatchesDeviceFilter(std::uint16_t vendor_id, std::uint16_t product_id,
                                                 std::string_view serial,
                                                 std::uint16_t filter_vendor_id,
                                                 std::uint16_t filter_product_id,
                                                 std::string_view filter_serial) noexcept {
  if (filter_vendor_id != 0 && vendor_id != filter_vendor_id) {
    return false;
  }
  if (filter_product_id != 0 && product_id != filter_product_id) {
    return false;
  }
  if (!filter_serial.empty() && serial != filter_serial) {
    return false;
  }
  return true;
}

}  // namespace tetherkit::usb::detail
