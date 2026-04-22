# Glossary — Rails Test Parallelism Domain Terms

**Purpose:** Precise definitions for the entities and concepts that come up when reasoning about Rails test parallelization, transactional fixtures, connection pooling, and Capybara/Puma interaction. Every term below names exactly one thing. Use capitalized terms from this file in other docs to avoid the "what kind of worker do you mean" ambiguity.

---

## Core terms

| Term | Definition |
|---|---|
| **TestProcess** | The OS process running `bin/rails test` (or our harness). Has one Ruby runtime and one `ConnectionPool` per configured database. |
| **MinitestWorkerProcess** | An OS process *forked* by Rails when `parallelize(with: :processes)`. Has its own Ruby runtime and its own `ConnectionPool`, independent from siblings. Each MinitestWorkerProcess gets its own test database (`app_test_0`, `app_test_1`, …) per Rails PR #54984. |
| **MinitestWorkerThread** | A Ruby `Thread` spawned inside the TestProcess when `parallelize(with: :threads)`. Shares the TestProcess's Ruby runtime and `ConnectionPool` with all other MinitestWorkerThreads. |
| **TestThread** | Whichever thread is currently running a test body. In `:processes` mode: the MinitestWorkerProcess's main thread. In `:threads` mode: one of the MinitestWorkerThreads. In serial mode: the TestProcess's main thread. |
| **PumaTestServer** | An in-process Puma server instance Capybara starts *inside* the TestProcess so a SystemTest's HTTP requests can reach the RailsApp without crossing a process boundary. |
| **PumaRequestThread** | A `Thread` that PumaTestServer spawns from its own thread pool to handle one incoming HTTP request. Lives in the same TestProcess as the TestThread. |
| **BrowserProcess** | A *separate* OS process (Chrome, Firefox, etc.) running the actual browser that Capybara is driving. Communicates with the TestProcess over a WebDriver/CDP socket. Makes HTTP requests to PumaTestServer. |
| **Connection** | An `ActiveRecord::ConnectionAdapters::AbstractAdapter` instance wrapping one libpq `PGconn`. One Ruby object, one socket to the Postgres backend. |
| **ConnectionPool** | `ActiveRecord::ConnectionAdapters::ConnectionPool`. Owns N Connections, tracks which one is leased to which thread via ConnectionLease. |
| **ConnectionLease** | The pool's per-thread bookkeeping: `leases[Thread.current] → Connection`. With `IsolatedExecutionState.isolation_level = :thread`, this is per-OS-thread. |
| **PinnedConnection** | The single Connection that `ConnectionPool#pin_connection!` designates as "always return this one, regardless of ConnectionLease." Overrides the per-thread ConnectionLease mechanism. |
| **TestDatabase** | The Postgres database tests run against. With `:processes` parallelization, multiple TestDatabases exist (one per MinitestWorkerProcess). With `:threads` or serial, one TestDatabase is shared across all workers. |
| **SystemTest** | A test that drives a real browser (via Capybara + BrowserProcess) through the full HTTP stack. Exercises TestThread↔PumaRequestThread visibility. |

## The concurrency primitives

| Term | Definition |
|---|---|
| **NullLock** | `ActiveSupport::Concurrency::NullLock`. A no-op synchronize: `def synchronize; yield; end`. Installed on a Connection when `pin_connection!(lock_threads=false)` is called (or when no thread-locking is requested at all). Provides no serialization. |
| **ThreadMonitor** | `ActiveSupport::Concurrency::ThreadMonitor`. A reentrant Ruby-level mutex. Installed on a Connection when `pin_connection!(lock_threads=true)` is called. Serializes all threads accessing the Connection. |
| **IsolatedExecutionState** | `ActiveSupport::IsolatedExecutionState`. Ruby-level mechanism for per-thread or per-fiber task-local state. Default `isolation_level = :thread` means ConnectionLease keys by `Thread.current`; `:fiber` keys by `Fiber.current`. |
| **SavePoint** | A Postgres nested-transaction checkpoint. Created when `begin_transaction` is called on a Connection that's already inside a transaction. `ROLLBACK TO SAVEPOINT` undoes work back to that point without ending the outer transaction. |

---

## Scenario 1: SystemTest visibility, the intended use of PinnedConnection

One TestProcess runs a SystemTest. Capybara starts a PumaTestServer inside the TestProcess.

1. TestThread runs `User.create!(email: "x@y.com")`.
2. Capybara asks BrowserProcess to navigate to `/users`.
3. BrowserProcess issues an HTTP request to PumaTestServer (both inside the TestProcess's address space... wait, BrowserProcess is separate — it issues over TCP to PumaTestServer's port).
4. PumaTestServer assigns the request to a fresh PumaRequestThread.
5. PumaRequestThread runs the controller, which does `User.find_by(email: "x@y.com")`.

**Without pin_connection!** (production-style per-thread connections):
- `ConnectionLease[TestThread] = Connection_A`; TestThread's INSERT is on Connection_A inside TestThread's transaction.
- `ConnectionLease[PumaRequestThread] = Connection_B` (different Thread ⇒ different lease ⇒ different Connection).
- Per PG MVCC, Connection_B cannot see Connection_A's uncommitted INSERT.
- SystemTest fails: `find_by` returns nil.

**With pin_connection!(lock_threads=false)** (the Rails test default):
- `pool.@pinned_connection = Connection_P`; `ConnectionPool#connection` now returns Connection_P for every thread, ignoring ConnectionLease.
- TestThread's INSERT goes on Connection_P inside the (shared) transaction.
- PumaRequestThread's SELECT goes on the same Connection_P — sees the uncommitted INSERT.
- SystemTest passes.

## Scenario 2: The `:threads` race

Rails' `parallelize(with: :threads)` spawns N MinitestWorkerThreads in the TestProcess. They all share the single ConnectionPool and its `@pinned_connection = Connection_P`.

Concurrently:
- Multiple MinitestWorkerThreads call `setup_transactional_fixtures` → `pool.pin_connection!(false)`. Unsynchronized writes to `@pinned_connection`, `@pinned_connections_depth`, `@connections`.
- Each calls `begin_transaction` on Connection_P — nested SavePoints on one shared stack, but unpin and commit pop whichever SavePoint happens to be on top, not necessarily the caller's.
- Each executes SQL on Connection_P concurrently. Because `pin_connection!(false)` leaves NullLock on the Connection, multiple libpq calls hit one PGconn simultaneously → `double free or corruption` in libpq.

That's the reproduced crash.

## Scenario 3: Why `:processes` is safe

Rails' `parallelize(with: :processes)` (the default) forks N MinitestWorkerProcesses. Each is a distinct OS process with its own:

- Ruby runtime (no shared Ruby objects)
- ConnectionPool (no shared Connections)
- TestDatabase (per PR #54984: `app_test_0`, `app_test_1`, …)
- PumaTestServer (when running SystemTests; each process has its own)

Within one MinitestWorkerProcess, at most one TestThread runs at a time, plus its own PumaRequestThread(s) when needed. The pin_connection! pattern works because the TestThread↔PumaRequestThread sharing it was designed for happens inside one process. Across MinitestWorkerProcesses, nothing is shared, so no race is possible.

## Scenario 4: What production Rails does (for contrast)

In a production Rails app serving HTTP:

- PumaServer (not PumaTestServer — same gem, different role) handles requests via PumaRequestThreads.
- No pin_connection!. `ConnectionLease[PumaRequestThread] = Connection_N` — each request gets its own Connection for the request's lifetime.
- Multiple requests on different PumaRequestThreads have different Connections, each with its own transaction. PG handles isolation natively via MVCC.
- This is the per-thread-connection pattern the test mode deliberately *disables* with pin_connection!.

---

## How to use this glossary

When writing about this domain, pick the precise term. "Worker" is not a term here — it's ambiguous. Always one of:

- MinitestWorkerProcess (OS process, `:processes` mode)
- MinitestWorkerThread (Ruby Thread, `:threads` mode)
- PumaRequestThread (Ruby Thread inside a PumaTestServer or PumaServer)
- TestThread (whatever thread is running the current test body — often clearer than picking between the two above)

Same discipline for "connection": distinguish Connection (AR object), PGconn (libpq-level), PinnedConnection (the shared one), ConnectionPool (the pool), ConnectionLease (the bookkeeping).

Same for "database": distinguish TestDatabase (Postgres-level) from Connection (client side).

New terms get added here *with a clear definition* before being used elsewhere in our docs.
