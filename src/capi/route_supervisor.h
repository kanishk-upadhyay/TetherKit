// 主动式全局默认路由守护器（Option B）。
//
// 当用户勾选「设为默认路由」后，macOS 上的 Wi-Fi（en0）或 configd 可能在
// 重新关联或网络状态刷新时把全局默认路由切走。本模块通过 SCDynamicStore 监听
// 加上周期性轮询兜底，在发现默认路由被抢占或丢失时立即重新切回 TetherKit 的
// feth 网关，并在切回前记录新的非 feth 网关以便断开时恢复。
#pragma once

#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <thread>

namespace tetherkit::capi {

struct RouteSnapshot {
  std::string interface;
  std::string gateway;
};

enum class RouteSupervisorAction {
  kNone,
  kPromote,
};

struct RouteSupervisorDecision {
  RouteSupervisorAction action = RouteSupervisorAction::kNone;
  /// 若非空，调用方在重新切换默认路由前应将其记为「原来的默认网关」。
  std::optional<std::string> record_previous_router;
};

/// 纯决策函数：根据期望的 (interface, router) 与当前系统默认路由快照，
/// 判断是否需要主动修复默认路由，以及是否需要记录新的原网关。
[[nodiscard]] RouteSupervisorDecision EvaluateRouteSupervisorAction(
    std::string_view desired_interface,
    std::string_view desired_router,
    const std::optional<RouteSnapshot>& current_route) noexcept;

class RouteSupervisor final {
 public:
  using QueryRouteFn = std::function<std::optional<RouteSnapshot>()>;
  using PromoteRouteFn = std::function<bool(std::string_view router,
                                            std::optional<std::string_view> previous_router)>;
  using IsInterfaceAliveFn = std::function<bool(std::string_view interface_name)>;

  RouteSupervisor(QueryRouteFn query_route, PromoteRouteFn promote_route,
                  std::chrono::milliseconds poll_interval = std::chrono::milliseconds{2000},
                  IsInterfaceAliveFn is_interface_alive = nullptr);
  ~RouteSupervisor();

  RouteSupervisor(const RouteSupervisor&) = delete;
  RouteSupervisor& operator=(const RouteSupervisor&) = delete;

  /// 启动或更新守护目标（接口名与期望网关）。
  void StartOrUpdate(std::string interface_name, std::string router);

  /// 暂停或恢复守护（重连期间暂停，避免阻塞其他可用网络；恢复时立即检查一次）。
  void SetPaused(bool paused);

  /// 停止守护并等待后台线程退出。不修改路由表。
  void Stop();

  /// 立即触发一次路由检查（由 SCDynamicStore 回调或单元测试调用）。
  void NotifyRouteChanged();

  [[nodiscard]] bool IsRunning() const noexcept;
  [[nodiscard]] bool IsPaused() const noexcept;
  [[nodiscard]] std::string DesiredInterface() const;

 private:
  void RunLoop();
  void CheckOnce();

  QueryRouteFn query_route_;
  PromoteRouteFn promote_route_;
  std::chrono::milliseconds poll_interval_;
  std::chrono::milliseconds current_wait_interval_;
  IsInterfaceAliveFn is_interface_alive_;
  bool consecutive_promote_failures_ = false;

  mutable std::mutex lifecycle_mutex_;
  mutable std::mutex mutex_;
  std::condition_variable cv_;
  bool running_ = false;
  bool paused_ = false;
  bool stop_requested_ = false;
  bool wake_requested_ = false;
  std::uint64_t target_generation_ = 0;
  std::string desired_interface_;
  std::string desired_router_;
  std::thread thread_;
};

/// 供同进程 session 生命周期联动：重连期间暂停、恢复后立即重查、停机时停止。
void SetGlobalRouteSupervisorPaused(bool paused);
void StopGlobalRouteSupervisor();

/// 重连宽限期到期时把全局默认路由还给其它网络（恢复记录的上一跳网关，
/// 或删除 TetherKit 写入的默认路由）。不停止守护器 —— 重连成功后它仍会
/// 重新提升。
void RestoreGlobalDefaultRoute();

}  // namespace tetherkit::capi
