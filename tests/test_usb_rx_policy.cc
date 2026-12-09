// RX 重提交失败分类策略测试。
//
// 覆盖一条真实的误判：接口短暂恢复期间 libusb 返回 NOT_FOUND/OTHER，旧实现
// 立刻认定设备拔了，导致该不该重连的时候反复重连。这里锁定「只有 NO_DEVICE
// 是硬信号，其它错误要连续失败到阈值」的规则。
#include <doctest.h>

#include "rx_error_policy.h"

using tetherkit::usb::detail::ClassifyRxResubmitFailure;
using tetherkit::usb::detail::kMaxConsecutiveRxResubmitFailures;
using tetherkit::usb::detail::RxResubmitOutcome;

TEST_SUITE("usb.rx_policy") {
TEST_CASE("no-device is always an immediate unplug") {
  CHECK(ClassifyRxResubmitFailure(true, 1) == RxResubmitOutcome::kDeclareDeviceGone);
  CHECK(ClassifyRxResubmitFailure(true, 0) == RxResubmitOutcome::kDeclareDeviceGone);
}

TEST_CASE("transient resubmit failures do not tear down the link") {
  // 这正是 12 月 9 日重连风暴的触发点：NOT_FOUND/OTHER 一次就重连。
  for (std::uint32_t failures = 1; failures < kMaxConsecutiveRxResubmitFailures;
       ++failures) {
    CHECK(ClassifyRxResubmitFailure(false, failures) == RxResubmitOutcome::kRetryLater);
  }
}

TEST_CASE("sustained failures eventually declare the device gone") {
  CHECK(ClassifyRxResubmitFailure(false, kMaxConsecutiveRxResubmitFailures) ==
        RxResubmitOutcome::kDeclareDeviceGone);
  CHECK(ClassifyRxResubmitFailure(false, kMaxConsecutiveRxResubmitFailures + 1) ==
        RxResubmitOutcome::kDeclareDeviceGone);
}
}
