// 重连收尾的纯策略。
//
// 单独放在这里而不是埋在 Runtime::RunControlLoop 里，是为了能被单元测试覆盖：
// 「停止请求恰好在重连过程中到达」曾经会让控制循环继续解引用已经被
// StopDataPathKeepFeth() 置空的 bridge_，直接把 helper 打崩，并留下 feth 网卡
// 与默认路由没人清理。
#pragma once

namespace tetherkit::core::detail {

/// HandleDeviceLost() 返回后，控制循环能否安全地继续使用 bridge_/state_machine_。
///
/// 三个条件缺一不可：
///   * 没有致命错误 —— 否则外层要 break，交给 Teardown() 收尾；
///   * 用户没有在重连期间请求停止 —— 此时 bridge_ 可能仍是 nullptr；
///   * 重连真的把桥接与状态机重建出来了。
[[nodiscard]] constexpr bool CanContinueAfterDeviceLost(bool fatal_error, bool stop_requested,
                                                        bool has_bridge,
                                                        bool has_state_machine) noexcept {
  return !fatal_error && !stop_requested && has_bridge && has_state_machine;
}

}  // namespace tetherkit::core::detail
