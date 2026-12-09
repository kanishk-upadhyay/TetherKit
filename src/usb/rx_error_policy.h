// bulk IN 重提交失败的分类策略。
//
// 背景：darwin 后端在接口/管道短暂恢复期间会用 LIBUSB_ERROR_NOT_FOUND 或
// LIBUSB_ERROR_OTHER 回应 libusb_submit_transfer —— 这**不代表设备拔了**。
// 早期实现把这两种错误和最后一次传输回收都当成「设备消失」，一次瞬时 RX
// 抖动就会拆掉 RNDIS/BPF/桥接，并在设备仍在总线上时反复重连。
//
// 这里把判定抽成纯函数，既能被单元测试覆盖，也让「什么才算真的拔掉」只有
// 一处定义。
#pragma once

#include <cstdint>

namespace tetherkit::usb::detail {

/// 连续多少次「可恢复」的重提交失败后，才认为链路真的坏了。
///
/// 取 8 而不是 RX 池大小（16）：留出一半余量，短暂恢复仍能自愈；真的坏掉
/// 时也能在池被耗尽前上报，避免 RX 永久停在 0。
inline constexpr std::uint32_t kMaxConsecutiveRxResubmitFailures = 8;

enum class RxResubmitOutcome {
  /// 先不判定断开：该槽位退役，等待后续成功传输重置计数。
  kRetryLater,
  /// 确认设备已断开，交给上层走重连。
  kDeclareDeviceGone,
};

/// 分类一次重提交失败。
///
/// @param is_no_device        libusb 是否返回 LIBUSB_ERROR_NO_DEVICE（唯一硬信号）
/// @param consecutive_failures 含本次在内的连续失败次数
[[nodiscard]] constexpr RxResubmitOutcome ClassifyRxResubmitFailure(
    bool is_no_device, std::uint32_t consecutive_failures) noexcept {
  if (is_no_device) {
    return RxResubmitOutcome::kDeclareDeviceGone;
  }
  if (consecutive_failures >= kMaxConsecutiveRxResubmitFailures) {
    return RxResubmitOutcome::kDeclareDeviceGone;
  }
  return RxResubmitOutcome::kRetryLater;
}

}  // namespace tetherkit::usb::detail
