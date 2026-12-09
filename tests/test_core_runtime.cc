// 控制循环重连收尾的策略测试。
//
// 这里覆盖的是一条真实的崩溃路径：用户在「正在重连」时按下断开，控制线程从
// HandleDeviceLost() 返回后 bridge_ 仍然是 nullptr，旧代码会无条件调用
// bridge_->Snapshot()，helper 直接段错误，feth 与默认路由被遗留在内核里。
#include <doctest.h>

#include "reconnect_policy.h"

using tetherkit::core::detail::CanContinueAfterDeviceLost;

TEST_SUITE("core.runtime") {
TEST_CASE("recovery only continues after a fully rebuilt data path") {
  CHECK(CanContinueAfterDeviceLost(false, false, true, true));

  // 重连耗尽 / 其它致命错误：必须退出循环走 Teardown。
  CHECK_FALSE(CanContinueAfterDeviceLost(true, false, true, true));

  // 重连尚未成功：bridge_ 还是 nullptr。
  CHECK_FALSE(CanContinueAfterDeviceLost(false, false, false, true));
  CHECK_FALSE(CanContinueAfterDeviceLost(false, false, true, false));
}

TEST_CASE("disconnect during reconnect never resumes the loop") {
  // 停止请求已置位，且重连还没重建出桥接 —— 这正是按下「断开」时的状态。
  CHECK_FALSE(CanContinueAfterDeviceLost(false, true, false, false));

  // 即使桥接侥幸已重建，停止请求也必须让循环退出。
  CHECK_FALSE(CanContinueAfterDeviceLost(false, true, true, true));
}
}
