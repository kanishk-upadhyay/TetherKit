#include <doctest.h>

#include <atomic>
#include <chrono>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

#include "route_supervisor.h"

namespace tetherkit::capi {
namespace {

TEST_SUITE("capi.route_supervisor") {
  TEST_CASE("EvaluateRouteSupervisorAction returns kNone when tether route is active") {
    const RouteSnapshot current{.interface = "feth0", .gateway = "10.134.207.106"};
    const auto decision =
        EvaluateRouteSupervisorAction("feth0", "10.134.207.106", current);
    CHECK(decision.action == RouteSupervisorAction::kNone);
    CHECK(!decision.record_previous_router.has_value());
  }

  TEST_CASE("EvaluateRouteSupervisorAction promotes when default route is missing") {
    const auto decision =
        EvaluateRouteSupervisorAction("feth0", "10.134.207.106", std::nullopt);
    CHECK(decision.action == RouteSupervisorAction::kPromote);
    CHECK(!decision.record_previous_router.has_value());
  }

  TEST_CASE("EvaluateRouteSupervisorAction promotes when gateway differs on same interface") {
    const RouteSnapshot current{.interface = "feth0", .gateway = "10.134.207.1"};
    const auto decision =
        EvaluateRouteSupervisorAction("feth0", "10.134.207.106", current);
    CHECK(decision.action == RouteSupervisorAction::kPromote);
    CHECK(!decision.record_previous_router.has_value());
  }

  TEST_CASE("EvaluateRouteSupervisorAction records non-feth gateway and promotes aggressively") {
    const RouteSnapshot current{.interface = "en0", .gateway = "192.168.1.1"};
    const auto decision =
        EvaluateRouteSupervisorAction("feth0", "10.134.207.106", current);
    CHECK(decision.action == RouteSupervisorAction::kPromote);
    REQUIRE(decision.record_previous_router.has_value());
    CHECK(*decision.record_previous_router == "192.168.1.1");
  }

  TEST_CASE("EvaluateRouteSupervisorAction does not record another feth gateway as previous") {
    const RouteSnapshot current{.interface = "feth2", .gateway = "10.0.0.1"};
    const auto decision =
        EvaluateRouteSupervisorAction("feth0", "10.134.207.106", current);
    CHECK(decision.action == RouteSupervisorAction::kPromote);
    CHECK(!decision.record_previous_router.has_value());
  }

  TEST_CASE("EvaluateRouteSupervisorAction returns kNone for empty desired config") {
    const RouteSnapshot current{.interface = "en0", .gateway = "192.168.1.1"};
    CHECK(EvaluateRouteSupervisorAction("", "10.134.207.106", current).action ==
          RouteSupervisorAction::kNone);
    CHECK(EvaluateRouteSupervisorAction("feth0", "", current).action ==
          RouteSupervisorAction::kNone);
  }

  TEST_CASE("RouteSupervisor re-asserts tether route when another interface takes over") {
    std::mutex mu;
    RouteSnapshot active{.interface = "en0", .gateway = "192.168.1.1"};
    std::atomic<int> promote_calls{0};
    std::string recorded_previous;

    RouteSupervisor supervisor(
        [&]() -> std::optional<RouteSnapshot> {
          const std::lock_guard<std::mutex> guard(mu);
          return active;
        },
        [&](std::string_view router, std::optional<std::string_view> previous) -> bool {
          const std::lock_guard<std::mutex> guard(mu);
          if (previous.has_value()) {
            recorded_previous = std::string{*previous};
          }
          active = RouteSnapshot{.interface = "feth0", .gateway = std::string{router}};
          promote_calls.fetch_add(1, std::memory_order_release);
          return true;
        },
        std::chrono::milliseconds{50});

    supervisor.StartOrUpdate("feth0", "10.134.207.106");
    CHECK(supervisor.IsRunning());
    supervisor.NotifyRouteChanged();

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
    while (promote_calls.load(std::memory_order_acquire) == 0 &&
           std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(std::chrono::milliseconds{10});
    }

    CHECK(promote_calls.load(std::memory_order_acquire) >= 1);
    {
      const std::lock_guard<std::mutex> guard(mu);
      CHECK(recorded_previous == "192.168.1.1");
      CHECK(active.interface == "feth0");
      CHECK(active.gateway == "10.134.207.106");
    }

    supervisor.Stop();
    CHECK(!supervisor.IsRunning());
  }

  TEST_CASE("RouteSupervisor yields while paused and resumes on unpause") {
    std::atomic<int> promote_calls{0};
    RouteSupervisor supervisor(
        []() -> std::optional<RouteSnapshot> {
          return RouteSnapshot{.interface = "en0", .gateway = "192.168.1.1"};
        },
        [&](std::string_view /*router*/, std::optional<std::string_view> /*previous*/) -> bool {
          promote_calls.fetch_add(1, std::memory_order_release);
          return true;
        },
        std::chrono::milliseconds{20});

    supervisor.StartOrUpdate("feth0", "10.134.207.106");
    supervisor.SetPaused(true);
    CHECK(supervisor.IsPaused());
    const int before_pause_count = promote_calls.load(std::memory_order_acquire);
    supervisor.NotifyRouteChanged();
    std::this_thread::sleep_for(std::chrono::milliseconds{60});
    CHECK(promote_calls.load(std::memory_order_acquire) == before_pause_count);

    supervisor.SetPaused(false);
    CHECK(!supervisor.IsPaused());
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
    while (promote_calls.load(std::memory_order_acquire) == before_pause_count &&
           std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(std::chrono::milliseconds{10});
    }
    CHECK(promote_calls.load(std::memory_order_acquire) > before_pause_count);

    supervisor.Stop();
  }

  TEST_CASE("RouteSupervisor auto-stops when target interface disappears") {
    std::atomic<bool> alive{true};
    std::atomic<int> promote_calls{0};
    RouteSupervisor supervisor(
        []() -> std::optional<RouteSnapshot> {
          return RouteSnapshot{.interface = "en0", .gateway = "192.168.1.1"};
        },
        [&](std::string_view /*router*/, std::optional<std::string_view> /*previous*/) -> bool {
          promote_calls.fetch_add(1, std::memory_order_release);
          return true;
        },
        std::chrono::milliseconds{20},
        [&](std::string_view /*iface*/) -> bool {
          return alive.load(std::memory_order_acquire);
        });

    supervisor.StartOrUpdate("feth0", "10.134.207.106");
    alive.store(false, std::memory_order_release);
    supervisor.NotifyRouteChanged();

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
    while (supervisor.IsRunning() && std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(std::chrono::milliseconds{10});
    }
    CHECK(!supervisor.IsRunning());
    CHECK(promote_calls.load(std::memory_order_acquire) == 0);
    supervisor.Stop();
  }

  TEST_CASE("RouteSupervisor can be restarted after auto-stopping") {
    // 自动停机是工作线程**自己**把 running_ 置 false 的。重启时必须先让旧线程
    // 真正退出再复用 stop_requested_，否则旧线程会活下来、和新的线程一起改路由。
    std::atomic<bool> alive{true};
    std::atomic<int> promote_calls{0};
    RouteSupervisor supervisor(
        []() -> std::optional<RouteSnapshot> {
          return RouteSnapshot{.interface = "en0", .gateway = "192.168.1.1"};
        },
        [&](std::string_view /*router*/, std::optional<std::string_view> /*previous*/) -> bool {
          promote_calls.fetch_add(1, std::memory_order_release);
          return true;
        },
        std::chrono::milliseconds{20},
        [&](std::string_view /*iface*/) -> bool {
          return alive.load(std::memory_order_acquire);
        });

    supervisor.StartOrUpdate("feth0", "10.134.207.106");
    alive.store(false, std::memory_order_release);
    supervisor.NotifyRouteChanged();
    const auto stop_deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
    while (supervisor.IsRunning() && std::chrono::steady_clock::now() < stop_deadline) {
      std::this_thread::sleep_for(std::chrono::milliseconds{10});
    }
    REQUIRE(!supervisor.IsRunning());

    alive.store(true, std::memory_order_release);
    promote_calls.store(0, std::memory_order_release);
    supervisor.StartOrUpdate("feth0", "10.134.207.106");
    CHECK(supervisor.IsRunning());

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
    while (promote_calls.load(std::memory_order_acquire) == 0 &&
           std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(std::chrono::milliseconds{10});
    }
    CHECK(promote_calls.load(std::memory_order_acquire) >= 1);
    supervisor.Stop();
    CHECK(!supervisor.IsRunning());
  }
}

}  // namespace
}  // namespace tetherkit::capi
