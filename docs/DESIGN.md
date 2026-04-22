# Threaded Actor Runner — Design

**Status:** Current design direction. Supersedes the process-pool recommendation in `SPIKE_REPORT.md §4` and the earlier `DESIGN_SPEC.md` module sketch.
**Date:** 2026-04-22
**Branch:** `port/rails-threaded-pattern`

---

## 1. Summary

An in-process threaded runner for RSpec that:

- Runs N **Actors** — each a Ruby `Thread` with its own `Connection` leased from the default `ConnectionPool`.
- Uses PG's native MVCC for per-Actor test isolation (each Actor wraps its Example in a transaction that rolls back).
- Supports SystemTests via **Connection borrowing** — a `Thread.current`-based mechanism that lets a PumaRequestThread use the originating Actor's `Connection` during the request, restoring visibility of the Actor's uncommitted transaction state.
- Extends cleanly to other cross-thread transports (Sidekiq, ActiveJob, ActionCable) via a small `ActorContext` abstraction, but ships only the HTTP (cookie) transport in v1.
- Relies on one small, targeted monkey-patch (~10 lines) against `ActiveRecord::ConnectionAdapters::ConnectionPool`'s `#connection` / `#lease_connection` methods.

Terms used here follow `GLOSSARY.md`: `TestProcess`, `Connection`, `ConnectionPool`, `ConnectionLease`, `PumaRequestThread`, `BrowserProcess`, etc.

## 2. Architecture

### 2.1 Actors and the example queue

- The TestProcess boots RailsApp once.
- N Actors are spawned as Ruby Threads from a `Concurrent::FixedThreadPool`, each with a unique `actor_id`.
- Each Actor leases a `Connection` from the default `ConnectionPool` at startup; the lease lives for the Actor's lifetime.
- A single `Thread::Queue` holds Example ids (or Example objects). Actors pull from it in a loop until a `:shutdown` sentinel is received.

### 2.2 Per-Example lifecycle inside an Actor

```
for each pulled example:
  # Establish the borrow marker so even the Actor's own code goes through the patched ConnectionPool
  Thread.current[:ar_borrowed_connection] = actor_connection

  actor_connection.transaction(joinable: false) do
    example.run(instance, reporter_channel)
    raise ActiveRecord::Rollback
  end
end
```

No `pin_connection!`. No `clear_active_connections!`. Each Actor owns its Connection; PG's MVCC isolates uncommitted writes between Actors.

### 2.3 Reporter as an Actor

Results don't funnel through a mutex-wrapped shared formatter. Instead:

- A dedicated reporter thread owns the `RSpec::Core::Reporter`.
- Actors push `ExampleResult` objects onto a `Thread::Queue`.
- The reporter thread drains the queue and dispatches `example_started` / `example_finished` / `example_failed` etc. serially.

This replaces the `SynchronizedReporter` Mutex wrapper from the v1 harness. Under high concurrency the contention-per-notify is lower because the reporter thread is the only caller of the formatter.

### 2.4 ActorContext and Connection borrowing

Central abstraction for "this thread is currently operating on behalf of Actor N":

```ruby
module Harness::ActorContext
  def self.current_connection
    Thread.current[:ar_borrowed_connection]
  end

  def self.current_actor_id
    connection = current_connection
    connection && Harness::ActorRegistry.id_for(connection)
  end

  def self.with(actor_id)
    conn = Harness::ActorRegistry.connection_for(actor_id) or raise UnknownActor
    prev = Thread.current[:ar_borrowed_connection]
    Thread.current[:ar_borrowed_connection] = conn
    yield
  ensure
    Thread.current[:ar_borrowed_connection] = prev
  end
end
```

A registry (`Harness::ActorRegistry`) maps `actor_id ↔ Connection` — built at Actor startup, consulted by transport middlewares.

### 2.5 The ConnectionPool monkey-patch

```ruby
module Harness::ConnectionBorrowing
  def connection
    Thread.current[:ar_borrowed_connection] || super
  end

  def lease_connection
    Thread.current[:ar_borrowed_connection] || super
  end
end

ActiveRecord::ConnectionAdapters::ConnectionPool.prepend(Harness::ConnectionBorrowing)
```

Installed once at harness boot. Patches **two methods** whose signatures have not been meaningfully modified since `pin_connection!` was introduced in Rails `1dcb411429` (Feb 2024, 5 additive commits in 2 years per `git log -L`). When `Thread.current[:ar_borrowed_connection]` is set, the pool returns that Connection regardless of the normal `ConnectionLease` lookup; when unset, falls through to the stock behavior.

### 2.6 SystemTest cookie transport

The Actor running a SystemTest seeds the BrowserProcess with its `actor_id` as a cookie **before the first `visit`**:

```ruby
# For Selenium/Ferrum: a throwaway visit first, then set cookie (cookies are domain-scoped).
page.driver.visit("/") # or a lightweight endpoint
page.driver.set_cookie(name: "harness_actor_id", value: Harness::ActorContext.current_actor_id)
```

A Rack middleware mounted near the top of Rails' middleware stack in the TestProcess reads the cookie and wraps the request:

```ruby
class Harness::ActorRoutingMiddleware
  def initialize(app); @app = app; end
  def call(env)
    actor_id = Rack::Request.new(env).cookies["harness_actor_id"]
    return @app.call(env) unless actor_id
    Harness::ActorContext.with(actor_id) { @app.call(env) }
  end
end
```

Flow: TestThread (the Actor) `click_button`s → BrowserProcess issues HTTP request with cookie → PumaTestServer dispatches to PumaRequestThread → middleware fires first, resolves cookie → `ActorContext.with(actor_id) { app.call(env) }` → every `ActiveRecord::Base.connection` inside the request resolves to the Actor's Connection via the monkey-patch → SELECTs see the TestThread's uncommitted INSERTs. Assertion passes.

During the request, TestThread is blocked in Capybara. No concurrent access to the Connection. After the response, TestThread resumes, middleware's `ensure` clears `Thread.current`, PumaRequestThread goes back to non-borrowing behavior until the next request.

## 3. Extensibility: `ActorContext` transports

The ConnectionId is effectively a flow label — same pattern OpenTelemetry uses for trace IDs. Any cross-thread boundary where DB visibility is needed can propagate this label via a pair of send-side / receive-side adapters:

| Transport | Send-side adapter | Receive-side adapter |
|---|---|---|
| **HTTP (v1)** | Actor seeds cookie on BrowserProcess | Rack middleware → `ActorContext.with(cookie_id) { app.call(env) }` |
| Sidekiq (future) | Client middleware: stamp `job["harness_actor_id"]` | Server middleware: `ActorContext.with(job["harness_actor_id"]) { yield }` |
| ActiveJob (future) | `around_enqueue`: stash on job.metadata | `around_perform`: wrap in `ActorContext.with(...)` |
| ActionCable channel (future) | Actor sets actor_id on subscription | Server wraps message handling |

Each new transport is an isolated adapter (~20–30 lines). The core runner and `ActorContext` don't change when one is added. v1 ships only HTTP; the others land as drop-ins if real users surface real needs.

## 4. Scope

### In scope for v1

- Parallel execution of model specs, request specs, and any RSpec type whose examples use RSpec/Rails integration normally (transactional fixtures on, `use_transactional_tests = true` default).
- Parallel SystemTests with Capybara, via the cookie transport.
- Per-Actor DB isolation via PG MVCC + per-example transaction wrap + rollback.
- In-process execution on Linux with Ruby 4.0+.

### Out of scope for v1 (explicit constraint)

- **Async DB-touching jobs during SystemTests.** If a job enqueued during a SystemTest runs on a thread other than the PumaRequestThread (real Sidekiq worker, `ActiveJob :async` adapter with DB-using jobs), its Connection is outside the Actor's transaction and cannot see the test's uncommitted state. Suite must use `:inline` adapters (`Sidekiq::Testing.inline!`, `ActiveJob::Base.queue_adapter = :inline`) for SystemTest environments. Documented as a hard requirement.
- **Async non-DB work on other threads is fine** — ActionCable broadcasts of pre-computed data, CPU work, non-DB I/O. Our isolation model only cares about DB access.
- **Out-of-process Sidekiq workers during SystemTests.** The harness's `ActorRegistry` is in-memory in the TestProcess; cross-process Connection lookup isn't meaningful. This case is unsupported by Rails' default `:processes` parallelization too.
- Platforms without fork-free thread support (JRuby, Windows) — reconsider later.

### Deferred but planned

- Sidekiq / ActiveJob / ActionCable transports (per §3).
- A per-Connection Mutex mode for workloads that legitimately exercise Actor↔Puma concurrent DB access (edge cases like WebSocket-driven mid-test broadcasts with DB reads). Ship without it; add only if a real user case requires it.

## 5. Why not processes

Short version:

| | Threaded Actor (this design) | Process pool |
|---|---|---|
| Memory | Low (one process) | 2–3× |
| IPC | None (shared memory + Queue) | ~100+ lines (pipe + Marshal + worker coordination) |
| Monkey-patches | 1 module, 2 methods, ~10 lines | 0 |
| Rails-internals dependency | `#connection` / `#lease_connection` — stable since Feb 2024 | None |
| Cold-boot cost | Paid once | Paid N times (mitigated by pre-forking) |
| SystemTest handling | Cookie routing via `ActorContext` | Rails' `pin_connection!` works naturally inside each process |
| Suitability for I/O-bound workload | Clean match (GVL-released during DB waits; fibers-per-Actor feasible later) | Works but heavier per worker |

The earlier recommendation of process-pool was based on an overstated claim of Rails-internals churn. The git log (`pin_connection!`: 5 additive commits in 2 years since introduction; `connection_lease`: 1; `@leases`: 1; `IsolatedExecutionState.isolation_level=`: 1) shows the surface we'd touch is stable. The maintenance tax on Rails upgrades is "review on majors," not "breaks on minors."

Given the target workload (I/O-bound Rails suites with SystemTests) and the acceptable MVP constraints (async-DB-jobs out of scope), the threaded Actor design is lighter, simpler, and faster for roughly the same correctness guarantees.

## 6. What the implementation looks like

Rough file layout, adapted from the existing harness skeleton:

```
lib/harness/strategies/threaded.rb      # Strategy orchestrator (fork-pool for Actors)
lib/harness/actor.rb                    # Actor loop: lease conn, drain queue, run example in tx
lib/harness/actor_registry.rb           # actor_id ↔ Connection lookup
lib/harness/actor_context.rb            # Thread.current-based borrowing, `with(actor_id)` block
lib/harness/connection_borrowing.rb     # The monkey-patch module (prepended onto ConnectionPool)
lib/harness/reporter_thread.rb          # Reporter-actor: drains result queue, calls formatter
lib/harness/transports/http.rb          # Rack middleware + Capybara cookie setup
lib/harness/patches.rb                  # Installs connection_borrowing at harness boot
```

Estimate: ~200–300 lines of harness code total for the threaded strategy. No IPC. No DRb. No fork coordination.

## 7. Validation plan (before committing to full implementation)

Four focused experiments, each bounded to ~1 hour:

1. **Monkey-patch proves out.** Install `Harness::ConnectionBorrowing`, run a small RSpec suite serially, confirm behavior is unchanged. Just validates the patch doesn't break normal operation.
2. **Actor pool + per-Connection transaction rollback on model specs.** Run `spec/models/slow_spec.rb` (20 × ~50 ms) with N=2, 4, 8 Actors. Confirm PG isolation works (no contaminated state between tests). Measure wall time.
3. **`teardown_fixtures` sidestep check.** Confirm our borrowed Connection genuinely sidesteps `clear_active_connections!(:all)` — the borrow lives in `Thread.current`, not `@leases`. Verify with a diagnostic log that the borrowed Connection survives a teardown cycle.
4. **SystemTest cookie routing proof of concept.** One spec with `Widget.create!` + `visit`, assert visibility. Confirms the end-to-end TestThread → BrowserProcess → PumaRequestThread → ActorContext → borrowed-Connection chain.

If all four pass, the full implementation follows the pattern. If any fails, the specific failure drives the next step — not a speculative redesign.

## 8. Revision history

- **v0 (SPIKE_REPORT §4)**: Erlang-style fork-per-example. Abandoned due to per-example overhead.
- **v1 (DESIGN_SPEC §3)**: threaded, example-as-unit, no `before(:all)`. Correct direction; underspecified on how to handle rspec-rails/FixtureSupport and SystemTests.
- **v1.5 (this session's thrashing)**: attempted literal port of Rails' `:threads` parallelization pattern. Discovered upstream bug (libpq race under `pin_connection!(false)`). Preserved on `dead-end/threaded-transaction-rework` branch.
- **v2 (this document)**: Actor pattern with explicit Connection borrowing via monkey-patched `ConnectionPool`. Avoids `pin_connection!` entirely. SystemTests handled via cookie routing. Async-DB-jobs scoped out of MVP.

## 9. References

- `GLOSSARY.md` — terminology.
- `SPIKE_REPORT.md` — prior directions, all superseded here.
- `THREADED_PATTERN_NOTES.md` — annotated source citations for Rails' `pin_connection!`, `setup_transactional_fixtures`, etc. (Used to verify upstream behavior; not to be followed blindly.)
- `references/rails/activerecord/lib/active_record/connection_adapters/abstract/connection_pool.rb:366-407` — `pin_connection!` / `unpin_connection!` (sibling mechanism we're deliberately not using).
- `references/rails/activerecord/lib/active_record/test_fixtures.rb:173` — `clear_active_connections!(:all)` (the call we sidestep by storing borrow in `Thread.current` instead of `@leases`).
- `rspec-rails-8.0.4/lib/rspec/rails/adapters.rb:66-91` — `MinitestLifecycleAdapter`, the seam through which TestFixtures' hooks fire.
- rails/rails#50999 — "Decouple transactional fixtures and active connections" (introduced `pin_connection!`).
- rails/rails#31900 — original parallel testing PR (tenderlove/eileencodes): documents `:processes` as the default for good reason.
- rails/rails#57027 — Trilogy catches the same race our design avoids.
