# frozen_string_literal: true

require 'English'

# The scaffolding of the specs where two connections race, in one place: a run
# in a thread on a connection of its own, a hold that keeps a run inside its
# transaction until the example lets it go, the question whether a backend
# waits for a lock, and the end of the runs.
#
# Is THIS backend waiting for a lock? Asked by its pid, never as "the first
# waiter of the database" (LIMIT 1): another backend of the same test database
# may wait at the same moment (it turned a whole guard run red on 2026-12-04).
# And never a sleep of a guessed length: on a slow machine the second run has
# not reached the lock yet, and the spec passes without having raced.
#
# The cancel names its pids for the same reason: a cancel of every lock waiter
# of the database ends the statement of a backend that is not the example's.
#
# No spec asks pg_stat_activity for a lock waiter or cancels a backend itself
# (guard: spec/architecture/lock_waiter_by_pid_guard_spec.rb).
module LockWaits
  # The thread-local a run carries its name in: #in_thread sets it, #hold asks it.
  RUN = :lock_waits_run

  def backend_pid
    ActiveRecord::Base.connection.select_value('SELECT pg_backend_pid()')
  end

  # The name #in_thread gave the run of this thread, nil outside of one.
  def current_run
    Thread.current[RUN]
  end

  # Runs the block as the run `name` in a thread, on a connection of its own,
  # under `tenant` when one is given. Answers the thread and the pid of its
  # backend. The value of the thread is the block's; what the block raised is
  # read there too (Thread#value), not printed; #stop names it when the example
  # failed. An error of a class named in `answering` is the value of the thread
  # instead: a deadlock an example wants to name in an expectation. A run that
  # ends before it has a connection raises here what kept it from one.
  def in_thread(name = nil, tenant: nil, answering: [], &block)
    started = Queue.new
    thread = Thread.new do
      Thread.current[RUN] = name
      Thread.current.report_on_exception = false
      ActiveRecord::Base.connection_pool.with_connection do
        started << backend_pid
        tenant ? ActsAsTenant.with_tenant(tenant, &block) : block.call
      end
    rescue *Array(answering) => e
      e
    ensure
      started.close
      # `connection` keeps it for the whole thread. One that is left behind is set
      # up again by the reaper of the pool, in the middle of a later example.
      ActiveRecord::Base.connection_pool.release_connection
    end
    pid = Timeout.timeout(10) { started.pop } || raise(thread.value)
    [thread, pid]
  end

  # Holds the run named `name` inside its transaction until `release` is fed:
  # after `method` of `target` returned, or with `before: true` right before it
  # runs. `ready` is fed once the run stands there. The run is held the first
  # time it gets there; every later call and every other caller passes.
  def hold(target, method, name, ready, release, before: false)
    stood = false
    allow(target).to receive(method).and_wrap_original do |original, *arguments, **options, &block|
      stands = current_run == name && !stood
      stood ||= stands
      await_release(ready, release) if stands && before
      original.call(*arguments, **options, &block).tap { await_release(ready, release) if stands && !before }
    end
  end

  # True once the backend waits for a lock, false when it did not within
  # `within` seconds (it never needed one, or it already finished).
  def waiting_for_lock?(pid, within: 10)
    !lock_wait(pid, 'pid', within).nil?
  end

  # The statement the backend `pid` waits in for a lock, or nil when it did not
  # wait within `within` seconds. It counts once it was read twice in a row: the
  # view does not read the columns of a backend at one moment, so a single row
  # can name the statement before the one that waits. When the time is over, the
  # last reading stands.
  def waiting_statement(pid, within: 10)
    lock_wait(pid, 'query', within)
  end

  # The kind of lock the backend `pid` waits for, as PostgreSQL names it
  # ('advisory', 'transactionid', 'tuple'), or nil when it did not wait within
  # `within` seconds.
  def waiting_lock_kind(pid, within: 10)
    lock_wait(pid, 'wait_event', within)
  end

  # Ends the statement of each of `pids` that still waits for a lock, so a wait
  # that never ends fails its example instead of hanging the file. Only these
  # backends: the caller names the runs it started.
  def cancel_lock_waits(*pids)
    pids = pids.compact
    return if pids.empty?

    ActiveRecord::Base.connection.select_values(
      ActiveRecord::Base.sanitize_sql_array(
        ["SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE pid IN (?) AND wait_event_type = 'Lock'", pids]
      )
    )
  end

  # Whether the thread ended within `within` seconds. Thread#join raises what
  # the thread ended with; that is read by the example through #value.
  def ended?(thread, within:)
    thread.join(within)
    !thread.alive?
  rescue StandardError
    true
  end

  # Waits for the runs to end. What a run answered or raised is read by the
  # example through #value.
  def finish(*threads)
    threads.each { |thread| raise 'a run did not end' unless ended?(thread, within: 20) }
  end

  # Waits for the runs to end and answers what each of them answered. A run that
  # raised raises here.
  def values_of(*threads)
    finish(*threads)
    threads.map(&:value)
  end

  # The teardown of a race, for an ensure: ends the lock waits of `pids`, feeds
  # `release` and joins the threads (one that does not end is killed). What a
  # run raised is not raised here, or it would replace the failure that led here.
  # It may be the reason of that failure, so it is printed beside it.
  def stop(threads, pids, release)
    failure = $ERROR_INFO
    cancel_lock_waits(*pids)
    release&.<< true
    threads.compact.each { |thread| ended?(thread, within: 5) || thread.kill }
    threads.compact.each { |thread| name_error_of(thread, failure) } if failure
  end

  private

  # Prints what the run raised, unless it is the failure of the example itself.
  # A thread that ended with an error has the status nil.
  def name_error_of(thread, failure)
    thread.value if thread.status.nil?
  rescue StandardError => e
    warn "A run raised #{e.full_message(highlight: false, order: :top)}" unless e.equal?(failure)
  end

  def await_release(ready, release)
    ready << true
    release.pop
  end

  # The column of the backend's row in pg_stat_activity while it waits for a
  # lock, asked until it does or `within` seconds passed. The observer may be
  # inside a transaction or a request of its own: the statistics snapshot of a
  # transaction and the query cache would both answer the first reading again.
  def lock_wait(pid, column, within)
    sql = ActiveRecord::Base.sanitize_sql_array(
      ["SELECT #{column} FROM pg_stat_activity WHERE pid = ? AND wait_event_type = 'Lock'", pid]
    )
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    connection = ActiveRecord::Base.connection
    read = nil
    # The same statement again and again is what an N+1 looks like.
    Prosopite.pause do
      ActiveRecord::Base.uncached do
        loop do
          connection.execute('SELECT pg_stat_clear_snapshot()') if connection.transaction_open?
          before = read
          read = connection.select_value(sql)
          return read if read && (column != 'query' || read == before)
          return read if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep 0.01
        end
      end
    end
  end
end

RSpec.configure do |config|
  config.include LockWaits
end
