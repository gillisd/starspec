# Threaded Parallelization — Notes on the Rails Pattern

**Date:** 2026-04-22 (fresh branch, take 2)
**Purpose:** Capture my understanding of how Rails Minitest-threaded parallelization works, with file:line citations, BEFORE writing any strategy code. Validates that my mental model matches the source.

---

## 1. The lifecycle chain, fully annotated

### 1.1 rspec-rails installs the Minitest lifecycle hooks as RSpec hooks

`rspec-rails-8.0.4/lib/rspec/rails/adapters.rb:66-91` defines `MinitestLifecycleAdapter`:

```ruby
module MinitestLifecycleAdapter
  extend ActiveSupport::Concern
  included do |group|
    group.before { after_setup }       # fires as RSpec before(:each)
    group.after  { before_teardown }   # fires as RSpec after(:each)
    group.around do |example|
      before_setup
      example.run
      after_teardown
    end
  end
  # Default no-ops:
  def before_setup; end
  def after_setup; end
  def before_teardown; end
  def after_teardown; end
end
```

So for every example in a group that includes this adapter, the sequence is:

```
around start  →  before_setup  →  after_setup (via before(:each))  →
  <example body>  →
before_teardown (via after(:each))  →  after_teardown  →  around end
```

### 1.2 ActiveRecord::TestFixtures defines before_setup / after_teardown

`references/rails/activerecord/lib/active_record/test_fixtures.rb:9-18`:

```ruby
def before_setup # :nodoc:
  setup_fixtures
  super
end

def after_teardown # :nodoc:
  super
ensure
  teardown_fixtures
end
```

So:
- Start of `around`: `setup_fixtures` runs.
- End of `around`: `teardown_fixtures` runs (even on exception — `ensure`).

### 1.3 setup_fixtures → setup_transactional_fixtures → pin_connection!

`test_fixtures.rb:129-160` (setup_fixtures). If `run_in_transaction?` is true (default), calls `setup_transactional_fixtures`.

`test_fixtures.rb:192-225` (setup_transactional_fixtures):
1. `setup_shared_connection_pool` (share writing pool across roles)
2. For each writing pool: `pool.pin_connection!(lock_threads)` then `pool.lease_connection`
3. Subscribes to `!connection.active_record` to pin newly established connections

### 1.4 pin_connection! does three things on every call

`references/rails/activerecord/lib/active_record/connection_adapters/abstract/connection_pool.rb:366-379`:

```ruby
def pin_connection!(lock_thread) # :nodoc:
  @pinned_connection ||= (connection_lease&.connection || checkout)
  @pinned_connections_depth += 1
  unless @connections.include?(@pinned_connection)
    @connections << @pinned_connection
  end
  @pinned_connection.lock_thread = ActiveSupport::IsolatedExecutionState.context if lock_thread
  @pinned_connection.pinned = true
  @pinned_connection.begin_transaction joinable: false, _lazy: false
end
```

Key facts:
- `@pinned_connection ||= ...` — the pool re-uses the same connection across calls.
- `@pinned_connections_depth += 1` — tracks nesting.
- `begin_transaction` is called **every time**. First call opens a real transaction; subsequent calls open savepoints (since a transaction is already in progress).
- `lock_thread=` is what installs the Ruby-level serialization. Called only if `lock_thread` parameter is true.

### 1.5 lock_thread= chooses the actual lock

`abstract_adapter.rb:207-217`:

```ruby
def lock_thread=(lock_thread) # :nodoc:
  @lock =
    case lock_thread
    when Thread then ActiveSupport::Concurrency::ThreadMonitor.new
    when Fiber  then ::Monitor.new
    else             ActiveSupport::Concurrency::NullLock
    end
end
```

- `pin_connection!(true)` → `lock_thread = Thread.current` → `@lock = ThreadMonitor`. Real serialization across threads.
- `pin_connection!(false)` → `lock_thread=` not called, `@lock` stays at its initialized value (`NullLock`, set at `abstract_adapter.rb:181`).
- `NullLock.synchronize { yield }` is a no-op (`null_lock.rb:8-10`).

### 1.6 unpin_connection! rolls back the current transaction level

`connection_pool.rb:381-407`:

```ruby
def unpin_connection!
  @pinned_connection.lock.synchronize do
    @pinned_connections_depth -= 1
    connection = @pinned_connection
    @pinned_connection = nil if @pinned_connections_depth.zero?

    if connection.transaction_open?
      connection.rollback_transaction
    else
      clean = false
      connection.reset!
    end

    if @pinned_connection.nil?
      connection.pinned = false
      connection.steal!
      connection.lock_thread = nil
      checkin(connection)
    end
  end
  clean
end
```

So `unpin_connection!` always rolls back the top-of-stack transaction (real or savepoint). Only actually releases the connection when depth reaches 0.

### 1.7 teardown_fixtures → teardown_transactional_fixtures → unpin_connection!

`test_fixtures.rb:162-174` (teardown_fixtures):

```ruby
def teardown_fixtures
  teardown_asynchronous_queries_session
  if run_in_transaction?
    teardown_transactional_fixtures
  else
    ActiveRecord::FixtureSet.reset_cache
    invalidate_already_loaded_fixtures
  end
  ActiveRecord::Base.connection_handler.clear_active_connections!(:all)
end
```

`teardown_transactional_fixtures` (line 227): calls `pool.unpin_connection!` on each pool collected in setup, then `teardown_shared_connection_pool`.

The trailing `clear_active_connections!(:all)` at line 173 **runs every teardown regardless of `run_in_transaction?`**. With the connection already unpinned, this is idempotent.

---

## 2. Per-example pin/unpin semantics

Each RSpec example triggers the full `setup_fixtures → teardown_fixtures` cycle via the around hook. Which means:

- **Each example opens its own outer transaction** on the pool's pinned connection (via `begin_transaction` in `pin_connection!`), runs the body, and rolls back (via `unpin_connection!`).
- The pool's `@pinned_connection` is sticky across calls (due to `||=`), so while it looks like "shared," each example is fully wrapped in its own transaction.
- Depth counter tracks nesting if for some reason pin/unpin is called recursively, but in normal per-example usage it just goes 0→1→0.

## 3. How Rails makes threading work

`references/rails/activesupport/lib/active_support/testing/parallelize_executor.rb:36-49`:

```ruby
case parallelize_with
when :processes
  Testing::Parallelization.new(size, work_stealing: work_stealing)
when :threads
  ActiveSupport::TestCase.lock_threads = false if defined?(ActiveSupport::TestCase.lock_threads)
  distributor = (work_stealing ? ... : Testing::Parallelization::RoundRobinDistributor).new \
    worker_count: size
  Testing::Parallelization::ThreadPoolExecutor.new(size: size, distributor: distributor)
else
  raise ArgumentError, ...
end
```

The `:threads` branch does ONE thing to tell Rails it's a threaded run: `ActiveSupport::TestCase.lock_threads = false`. This `class_attribute` propagates to every test class that extends `ActiveRecord::TestFixtures` (which uses `class_attribute :lock_threads, default: true` at `test_fixtures.rb:37`).

Downstream effect: when `setup_transactional_fixtures` calls `pool.pin_connection!(lock_threads)`, it passes `false`, so the connection gets `NullLock` instead of `ThreadMonitor`.

## 4. The ThreadPoolExecutor worker loop

`references/rails/activesupport/lib/active_support/testing/parallelization/thread_pool_executor.rb`:

```ruby
def start
  size.times { |worker_id| @pool.post { worker_loop(worker_id) } }
end

private
def worker_loop(worker_id)
  while job = @distributor.take(worker_id: worker_id)
    klass, method, reporter = job
    reporter.synchronize { reporter.prerecord klass, method }
    result = if Minitest.respond_to? :run_one_method
      Minitest.run_one_method klass, method
    else
      klass.new(method).run
    end
    reporter.synchronize { reporter.record result }
  end
end
```

Structure:
- `Concurrent::FixedThreadPool.new(size)` (line 17)
- N workers, each calling `worker_loop(worker_id)` once
- Inside: take a test from the distributor, wrap reporter calls in `synchronize`, run the test
- Minitest's `reporter.synchronize` is built-in — I need to provide it for RSpec via `SynchronizedReporter`

Rails does **not** do anything special around DB connections in the worker loop. No pin, no checkout, no transaction wrap. All that happens inside the test framework's lifecycle (ActiveRecord::TestFixtures via before_setup/after_teardown).

## 5. Mapping to our Threaded strategy

Our harness needs the exact RSpec-equivalent of what Rails does for Minitest:

| Rails (Minitest) | Our harness (RSpec) |
|---|---|
| `ActiveSupport::TestCase.lock_threads = false` (class_attribute propagates to subclasses) | Walk `RSpec.world.example_groups` post-load, set `lock_threads = false` on each (ExampleGroup inherits `ActiveRecord::TestFixtures`, which defines the class_attribute) |
| `Minitest.parallel_executor = ThreadPoolExecutor.new(...)` then Minitest calls `start` | Our strategy builds `Concurrent::FixedThreadPool.new(workers)` and posts worker_loops directly |
| `reporter.synchronize { reporter.record result }` | `SynchronizedReporter` wrapping the stock reporter; our `example.run(instance, reporter)` calls go through it |
| `klass.new(method).run` | `example.run(example.example_group.new(example.inspect_output), reporter)` |
| Nothing else in worker | Nothing else in worker |

What the strategy **must not** do:
- Call `pin_connection!` / `unpin_connection!` itself.
- Call `ActiveRecord::Base.connection_pool.with_connection` itself.
- Wrap examples in `conn.transaction` itself.
- Set `use_transactional_fixtures = false`.
- Set `use_active_record = false`.
- Resize the connection pool.
- Override `IsolatedExecutionState.isolation_level`.

All of that is handled by the stack (rspec-rails adapters → ActiveRecord::TestFixtures → connection_pool). The ONE thing the harness does is set `lock_threads = false` on the groups. That mirrors `parallelize_executor.rb:41` literally.

## 6. Unknowns I'm NOT going to answer before implementing

These are questions whose answers I'd like but don't need in order to write a faithful port:

- *Why doesn't `NullLock` + concurrent PG calls on one connection segfault?* Rails ships this pattern. In practice it works. If our workload exposes an issue, diagnose then.
- *Why does `pin_connection!` call `begin_transaction` on every invocation rather than only the first?* The depth counter makes subsequent calls into savepoints, so it's not "wrong," but I don't know the motivation. Not load-bearing for our port.

## 7. The one-file strategy implementation I'll write

Before implementing, I'll re-read the ThreadPoolExecutor source one more time and port it directly. Expected shape:

```ruby
module Harness
  module Strategies
    class Threaded < Base
      DEFAULT_WORKERS = 4

      def run(examples, reporter)
        require "concurrent"
        workers = Integer(@opts[:workers] || DEFAULT_WORKERS)

        # Equivalent of ActiveSupport::TestCase.lock_threads = false
        set_groups_lock_threads_false(examples)

        result = build_result(workers, examples.length)
        queue = build_queue(examples, workers)
        results_mutex = Mutex.new

        reporter.report(examples.length) do
          m = Harness::Measurement.measure do
            tp = Concurrent::FixedThreadPool.new(workers)
            workers.times do |wid|
              tp.post { worker_loop(wid, queue, reporter, results_mutex, result) }
            end
            tp.shutdown
            tp.wait_for_termination
          end
          populate_totals(result, m)
        end

        result
      end

      private

      def worker_loop(...)
        loop do
          work = queue.pop; break if work == :shutdown
          er = run_example(work, reporter, worker_id: wid)
          results_mutex.synchronize { result.examples << er }
        end
      end

      def set_groups_lock_threads_false(examples)
        examples.map(&:example_group).uniq.each do |group|
          walk_ancestors(group) { |g| g.lock_threads = false if g.respond_to?(:lock_threads=) }
        end
      end
      # ...
    end
  end
end
```

No transaction wrapping. No connection management. The `lock_threads` walk + thread pool + synchronized reporter is the whole thing.

## 8. Validation plan

Run in this order, committing between, TRUNCATE widgets between:

1. `widget_spec.rb` on serial — baseline sanity
2. `widget_spec.rb` on threaded:workers=2 — smallest parallel case, should pass
3. `widget_spec.rb` on threaded:workers=4 — scaling up
4. `slow_spec.rb` on all three — first meaningful workload
5. `io_heavy_spec.rb` on all three — the target workload (should show largest speedup)

If any step fails, **stop and re-read the relevant Rails/rspec-rails source before touching code**.

---

## Reference quick-list

- Rails parallelize dispatch: `references/rails/activesupport/lib/active_support/testing/parallelize_executor.rb:36-49`
- Rails thread pool worker: `references/rails/activesupport/lib/active_support/testing/parallelization/thread_pool_executor.rb`
- TestFixtures lifecycle: `references/rails/activerecord/lib/active_record/test_fixtures.rb:9-18, 129-174, 192-236`
- TestFixtures class_attributes (inc. `lock_threads` default true): `test_fixtures.rb:34-39`
- `pin_connection!` / `unpin_connection!`: `references/rails/activerecord/lib/active_record/connection_adapters/abstract/connection_pool.rb:366-407`
- `lock_thread=` / lock types: `references/rails/activerecord/lib/active_record/connection_adapters/abstract_adapter.rb:181, 207-217`
- NullLock: `references/rails/activesupport/lib/active_support/concurrency/null_lock.rb`
- ThreadMonitor: `references/rails/activesupport/lib/active_support/concurrency/thread_monitor.rb`
- rspec-rails lifecycle adapter: `rspec-rails-8.0.4/lib/rspec/rails/adapters.rb:66-91`
- rspec-rails FixtureSupport: `rspec-rails-8.0.4/lib/rspec/rails/fixture_support.rb`
- RSpec Example#run: `references/references/rspec/rspec-core/lib/rspec/core/example.rb:239-290`
- RSpec Reporter: `references/references/rspec/rspec-core/lib/rspec/core/reporter.rb`
