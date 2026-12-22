# frozen_string_literal: true

require 'rails_helper'

# What: a spec where two connections race asks through LockWaits
#       (spec/support/lock_waits.rb) whether a backend waits for a lock, and ends
#       a wait through it: by the pid of the run it started. No spec asks
#       pg_stat_activity for a lock waiter or cancels a backend itself.
# Why:  until 2026-12-12 nine specs carried a copy of the question as "the first
#       backend of this database that waits for a lock" (LIMIT 1), and a copy of
#       "cancel every backend of this database that waits". Another backend of
#       the same test database may wait at the same moment: the question then
#       answers with its statement (a whole guard run was red that way on
#       2026-12-04), and the cancel ends a statement that is not the example's.
# How:  the state of that run, made on purpose: two backends wait for two
#       locks at once. Asked by pid, each answers with its own statement, and a
#       cancel that names one of them leaves the other waiting. Then the place:
#       the files under spec/ are read for a statement of their own.
RSpec.describe LockWaits do
  # Two connections that really wait: no fixture transaction, which would hand
  # every thread the one connection of the example.
  describe 'two backends that wait at the same moment', :real_transactions do
    let(:connection) { ActiveRecord::Base.connection }
    # Two keys of this file's own. The example holds both for its session; a run
    # asks for one of them for the length of its statement.
    let(:first_key) { 7_403_001 }
    let(:second_key) { 7_403_002 }

    def wait_for_key(key)
      in_thread do
        ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(#{key})")
        :got_the_lock
      end
    end

    before { connection.execute("SELECT pg_advisory_lock(#{first_key}), pg_advisory_lock(#{second_key})") }

    after { connection.execute('SELECT pg_advisory_unlock_all()') }

    it 'answers each pid with its own statement and its own kind of lock' do
      first, first_pid = wait_for_key(first_key)
      second, second_pid = wait_for_key(second_key)

      expect(waiting_statement(first_pid)).to eq("SELECT pg_advisory_xact_lock(#{first_key})")
      expect(waiting_statement(second_pid)).to eq("SELECT pg_advisory_xact_lock(#{second_key})")
      expect([waiting_lock_kind(first_pid), waiting_lock_kind(second_pid)]).to eq(%w[advisory advisory])
      expect(waiting_for_lock?(backend_pid, within: 0)).to be(false)
    ensure
      stop([first, second], [first_pid, second_pid], nil)
    end

    it 'ends the wait of the pid it is given and leaves the other one waiting' do
      first, first_pid = wait_for_key(first_key)
      second, second_pid = wait_for_key(second_key)
      expect([waiting_for_lock?(first_pid), waiting_for_lock?(second_pid)]).to eq([true, true])

      cancel_lock_waits(first_pid)

      expect(ended?(first, within: 10)).to be(true)
      expect { first.value }.to raise_error(ActiveRecord::QueryCanceled)
      expect(waiting_for_lock?(second_pid, within: 0)).to be(true)
      expect(second).to be_alive

      connection.execute("SELECT pg_advisory_unlock(#{second_key})")
      expect(values_of(second)).to eq([:got_the_lock])
    ensure
      stop([first, second], [first_pid, second_pid], nil)
    end

    it 'cancels nothing when it is given no pid' do
      waiting, pid = wait_for_key(first_key)
      expect(waiting_for_lock?(pid)).to be(true)

      cancel_lock_waits
      cancel_lock_waits(nil)

      expect(waiting_for_lock?(pid, within: 0)).to be(true)
    ensure
      stop([waiting], [pid], nil)
    end
  end

  # The view does not read the columns of one backend at one moment: a row can
  # name the statement before the one that waits. A spec that asked for a lock
  # was red that way on 2026-12-22, with a plain read as its answer.
  it 'answers with a statement only once it was read twice in a row' do
    readings = ['SELECT 1', 'SELECT pg_advisory_lock(1)', nil, 'SELECT pg_advisory_lock(2)', 'SELECT pg_advisory_lock(2)']
    allow(ActiveRecord::Base.connection).to receive(:select_value) { readings.shift }

    expect(waiting_statement(1)).to eq('SELECT pg_advisory_lock(2)')
    expect(readings).to be_empty
  end

  # A run prints nothing itself (an example may expect what it raised), so the
  # scaffolding has to say it: an example whose run died before its lock fails
  # with "execution expired", and nobody could tell why from the log.
  describe 'a run that raised', :real_transactions do
    def example_that_fails_with(failure)
      run, pid = in_thread { raise 'the reason of the run' }
      ended?(run, within: 10)
      raise failure if failure
    ensure
      stop([run], [pid], nil)
    end

    it 'is named beside the failure of its example, and does not replace it' do
      expect { expect { example_that_fails_with('the failure of the example') }.to raise_error('the failure of the example') }
        .to output(/A run raised .*#{File.basename(__FILE__)}.*the reason of the run \(RuntimeError\)/).to_stderr
    end

    it 'is not named when the example passed' do
      expect { example_that_fails_with(nil) }.not_to output.to_stderr
    end

    it 'raises in the example what kept it from a connection' do
      allow(ActiveRecord::Base.connection_pool).to receive(:with_connection).and_raise(ActiveRecord::ConnectionTimeoutError)

      expect { in_thread { :never } }.to raise_error(ActiveRecord::ConnectionTimeoutError)
    end
  end

  describe 'the place' do
    let(:support) { 'spec/support/lock_waits.rb' }
    let(:own) { [support, 'spec/architecture/lock_waiter_by_pid_guard_spec.rb'] }

    # The code of a file, comment lines left out: a header that says how a wait
    # is watched trips nothing.
    def code_of(path)
      File.readlines(path).reject { |line| line.lstrip.start_with?('#') }.join
    end

    def spec_files
      Dir[Rails.root.join('spec/**/*.rb')].map { |path| Pathname(path).relative_path_from(Rails.root).to_s }
    end

    # A file that names the activity view together with a wait event asks for a
    # lock waiter itself; the two may stand on different lines of one statement.
    # A file that names one of the two functions ends a backend itself.
    # Not seen: a statement put together from parts, a waiter counted in another
    # catalog (pg_locks, pg_blocking_pids), and a cancel through the client
    # library on a connection the spec opened itself.
    it 'leaves the question for a lock waiter and the cancel to LockWaits in every spec' do
      offenders = (spec_files - own).select do |path|
        code = code_of(path)
        (code.include?('pg_stat_activity') && code.include?('wait_event')) || code.match?(/pg_(?:cancel|terminate)_backend/)
      end

      expect(offenders).to eq([])
    end

    # The owner itself: every statement that reads the activity view names the
    # pids it is about, and none takes "the first" row.
    it 'asks the activity view by pid in the owner, and never for a first row' do
      statements = File.readlines(Rails.root.join(support))
                       .reject { |line| line.lstrip.start_with?('#') }
                       .grep(/pg_stat_activity/)

      expect(statements.size).to eq(2)
      expect(statements).to all(match(/WHERE pid (?:= \?|IN \(\?\)) AND wait_event_type = 'Lock'/))
      expect(code_of(Rails.root.join(support))).not_to match(/\bLIMIT\b/i)
    end
  end
end
