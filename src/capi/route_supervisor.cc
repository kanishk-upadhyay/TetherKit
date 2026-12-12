#include "route_supervisor.h"

#include <CoreFoundation/CoreFoundation.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <dispatch/dispatch.h>

#include <memory>
#include <utility>

#include "core_foundation_support.h"
#include "tetherkit/common/logging.h"

namespace tetherkit::capi {
namespace {

struct StoreCallbackState {
  std::mutex mutex;
  RouteSupervisor* supervisor = nullptr;
};

void OnDynamicStoreChanged(SCDynamicStoreRef /*store*/, CFArrayRef /*changed_keys*/, void* info) {
  auto* state = static_cast<StoreCallbackState*>(info);
  if (state == nullptr) {
    return;
  }
  const std::lock_guard<std::mutex> guard(state->mutex);
  if (state->supervisor != nullptr) {
    state->supervisor->NotifyRouteChanged();
  }
}

void RetainCallbackState(const void* info) {
  // 生命周期由 RunLoop 里的 shared_ptr 与 Stop 序列管理；这里只用于满足
  // SCDynamicStoreContext 的签名约束，实际指针由 RunLoop 持活。
  static_cast<void>(info);
}

}  // namespace

RouteSupervisorDecision EvaluateRouteSupervisorAction(
    std::string_view desired_interface,
    std::string_view desired_router,
    const std::optional<RouteSnapshot>& current_route) noexcept {
  if (desired_interface.empty() || desired_router.empty()) {
    return {};
  }
  if (!current_route.has_value()) {
    return RouteSupervisorDecision{
        .action = RouteSupervisorAction::kPromote,
        .record_previous_router = std::nullopt,
    };
  }
  if (current_route->interface == desired_interface &&
      current_route->gateway == desired_router) {
    return {};
  }

  std::optional<std::string> record_previous;
  if (!current_route->gateway.empty() && !current_route->interface.starts_with("feth") &&
      current_route->gateway != desired_router) {
    record_previous = current_route->gateway;
  }
  return RouteSupervisorDecision{
      .action = RouteSupervisorAction::kPromote,
      .record_previous_router = std::move(record_previous),
  };
}

RouteSupervisor::RouteSupervisor(QueryRouteFn query_route, PromoteRouteFn promote_route,
                                 std::chrono::milliseconds poll_interval,
                                 IsInterfaceAliveFn is_interface_alive)
    : query_route_(std::move(query_route)),
      promote_route_(std::move(promote_route)),
      poll_interval_(poll_interval),
      current_wait_interval_(poll_interval),
      is_interface_alive_(std::move(is_interface_alive)) {}

RouteSupervisor::~RouteSupervisor() {
  Stop();
}

void RouteSupervisor::StartOrUpdate(std::string interface_name, std::string router) {
  const std::lock_guard<std::mutex> lifecycle_guard(lifecycle_mutex_);
  std::thread stale_thread;
  {
    const std::lock_guard<std::mutex> guard(mutex_);
    desired_interface_ = std::move(interface_name);
    desired_router_ = std::move(router);
    ++target_generation_;
    paused_ = false;
    current_wait_interval_ = poll_interval_;
    consecutive_promote_failures_ = false;
    if (running_) {
      wake_requested_ = true;
      cv_.notify_all();
      return;
    }
    if (thread_.joinable()) {
      // ⚠️ 工作线程会**自己**判定「目标接口已消失」并先把 running_ 置 false、
      //    置 stop_requested_ 再退出。此刻它可能还没跑到循环里的退出检查。
      //    因此这里必须让 stop_requested_ 保持 true 直到 join 完成 —— 若现在
      //    清零（旧实现就是这样），旧线程会误以为还要继续跑，join 永远等不到
      //    它退出，而且新旧两个线程会同时改路由。
      stop_requested_ = true;
      cv_.notify_all();
      stale_thread = std::move(thread_);
    } else {
      stop_requested_ = false;
      wake_requested_ = false;
      running_ = true;
    }
  }
  if (stale_thread.joinable()) {
    stale_thread.join();
    const std::lock_guard<std::mutex> guard(mutex_);
    stop_requested_ = false;
    wake_requested_ = false;
    running_ = true;
  }
  const std::lock_guard<std::mutex> guard(mutex_);
  thread_ = std::thread([this] { RunLoop(); });
}

void RouteSupervisor::SetPaused(bool paused) {
  const std::lock_guard<std::mutex> guard(mutex_);
  if (paused_ == paused) {
    return;
  }
  paused_ = paused;
  if (!paused_ && running_) {
    current_wait_interval_ = poll_interval_;
    consecutive_promote_failures_ = false;
    wake_requested_ = true;
    cv_.notify_all();
  }
}

void RouteSupervisor::Stop() {
  const std::lock_guard<std::mutex> lifecycle_guard(lifecycle_mutex_);
  std::thread to_join;
  {
    const std::lock_guard<std::mutex> guard(mutex_);
    if (!running_ && !thread_.joinable()) {
      return;
    }
    stop_requested_ = true;
    cv_.notify_all();
    to_join = std::move(thread_);
    running_ = false;
  }
  if (to_join.joinable()) {
    to_join.join();
  }
}

void RouteSupervisor::NotifyRouteChanged() {
  const std::lock_guard<std::mutex> guard(mutex_);
  if (!running_) {
    return;
  }
  wake_requested_ = true;
  cv_.notify_all();
}

bool RouteSupervisor::IsRunning() const noexcept {
  const std::lock_guard<std::mutex> guard(mutex_);
  return running_;
}

bool RouteSupervisor::IsPaused() const noexcept {
  const std::lock_guard<std::mutex> guard(mutex_);
  return paused_;
}

std::string RouteSupervisor::DesiredInterface() const {
  const std::lock_guard<std::mutex> guard(mutex_);
  return desired_interface_;
}

void RouteSupervisor::CheckOnce() {
  std::string interface_name;
  std::string router;
  std::uint64_t generation = 0;
  {
    const std::lock_guard<std::mutex> guard(mutex_);
    if (stop_requested_ || !running_ || paused_) {
      return;
    }
    interface_name = desired_interface_;
    router = desired_router_;
    generation = target_generation_;
  }
  if (interface_name.empty() || router.empty() || !query_route_ || !promote_route_) {
    return;
  }

  if (is_interface_alive_ && !is_interface_alive_(interface_name)) {
    const std::lock_guard<std::mutex> guard(mutex_);
    if (target_generation_ == generation) {
      running_ = false;
      stop_requested_ = true;
      cv_.notify_all();
    }
    return;
  }

  const std::optional<RouteSnapshot> current = query_route_();
  const RouteSupervisorDecision decision =
      EvaluateRouteSupervisorAction(interface_name, router, current);
  if (decision.action != RouteSupervisorAction::kPromote) {
    const std::lock_guard<std::mutex> guard(mutex_);
    current_wait_interval_ = poll_interval_;
    consecutive_promote_failures_ = false;
    return;
  }

  const std::optional<std::string_view> previous =
      decision.record_previous_router.has_value()
          ? std::optional<std::string_view>{*decision.record_previous_router}
          : std::nullopt;
  if (promote_route_(router, previous)) {
    {
      const std::lock_guard<std::mutex> guard(mutex_);
      current_wait_interval_ = poll_interval_;
      consecutive_promote_failures_ = false;
    }
    TETHERKIT_INFO("默认路由守护器已将全局默认路由重新切回 {} ({})", router, interface_name);
  } else {
    bool log_first_failure = false;
    {
      const std::lock_guard<std::mutex> guard(mutex_);
      log_first_failure = !consecutive_promote_failures_;
      consecutive_promote_failures_ = true;
      current_wait_interval_ =
          std::min(current_wait_interval_ * 2, std::chrono::milliseconds{30'000});
    }
    if (log_first_failure) {
      TETHERKIT_WARN("默认路由守护器切回 {} ({}) 未生效，已退避重试", router, interface_name);
    }
  }
}

void RouteSupervisor::RunLoop() {
  auto callback_state = std::make_shared<StoreCallbackState>();
  {
    const std::lock_guard<std::mutex> guard(callback_state->mutex);
    callback_state->supervisor = this;
  }

  ScopedCFRef<SCDynamicStoreRef> store;
  dispatch_queue_t notify_queue =
      dispatch_queue_create("com.tetherkit.route-supervisor", DISPATCH_QUEUE_SERIAL);
  {
    SCDynamicStoreContext context{};
    context.info = callback_state.get();
    static_cast<void>(RetainCallbackState);
    store = ScopedCFRef<SCDynamicStoreRef>(SCDynamicStoreCreate(
        kCFAllocatorDefault, CFSTR("TetherKitRouteSupervisor"), OnDynamicStoreChanged, &context));
    if (store) {
      const ScopedCFRef<CFStringRef> key = MakeCFString("State:/Network/Global/IPv4");
      const void* keys_raw[] = {key.Get()};
      const ScopedCFRef<CFArrayRef> keys(
          CFArrayCreate(kCFAllocatorDefault, keys_raw, 1, &kCFTypeArrayCallBacks));
      if (keys && SCDynamicStoreSetNotificationKeys(store.Get(), keys.Get(), nullptr)) {
        SCDynamicStoreSetDispatchQueue(store.Get(), notify_queue);
      }
    }
  }

  while (true) {
    {
      std::unique_lock<std::mutex> lock(mutex_);
      const auto wait_for_duration = current_wait_interval_;
      cv_.wait_for(lock, wait_for_duration,
                   [this] { return stop_requested_ || wake_requested_; });
      if (stop_requested_) {
        break;
      }
      if (wake_requested_) {
        current_wait_interval_ = poll_interval_;
      }
      wake_requested_ = false;
    }
    CheckOnce();
  }

  if (store) {
    SCDynamicStoreSetDispatchQueue(store.Get(), nullptr);
  }
  {
    const std::lock_guard<std::mutex> guard(callback_state->mutex);
    callback_state->supervisor = nullptr;
  }
  if (notify_queue != nullptr) {
    // 等待已排队的回调全部跑完，确保 callback_state 在释放前不再被访问。
    dispatch_sync(notify_queue, ^{});
    dispatch_release(notify_queue);
  }
}

}  // namespace tetherkit::capi
