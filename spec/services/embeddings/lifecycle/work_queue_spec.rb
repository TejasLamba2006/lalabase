# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'
require_relative 'native_support'

# The real queue with its rows, and workers that come and go.
RSpec.describe Embeddings::Lifecycle::WorkJob, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }

  before do
    ActiveJob::Base.queue_adapter = :solid_queue
    # The old job of the same save has a queue of its own to look after.
    allow(EmbeddingProcessingJob).to receive(:perform_later).and_return(true)
  end

  def worker
    SolidQueue::Process.create!(kind: 'Worker', name: SecureRandom.uuid, pid: Process.pid, hostname: 'worker.example.com', last_heartbeat_at: Time.current)
  end

  # The save has other jobs in the queue as well.
  def claim(process)
    next_operation
    SolidQueue::Job.where.not(class_name: 'GenerationWork').delete_all
    SolidQueue::ReadyExecution.claim('*', 1, process.id).sole
  end

  # Nothing of the process that wrote the message is left but the row.
  def in_worker(&)
    next_operation
    ActsAsTenant.with_tenant(nil) { Embeddings::SourceChanges.with(Embeddings::Lifecycle::Participant.new(authority:), &) }
  ensure
    next_operation
  end

  def rows = SolidQueue::Job.where(class_name: 'GenerationWork')

  def run(claimed) = in_worker { claimed.perform }

  # The work alone. That it is done is never written down.
  def run_unconfirmed(claimed)
    in_worker { ActiveJob::Base.execute(claimed.job.arguments.merge('provider_job_id' => claimed.job_id)) }
  end

  # The process ends while the endpoint has the request and has not answered.
  def cut_off(claimed)
    asked = Queue.new
    wire.on_request = lambda do |_call|
      asked << true
      Queue.new.pop
    end
    thread, = in_thread(:worker) { run(claimed) }
    Timeout.timeout(20) { asked.pop }
    thread.kill.join
  end

  # A claim whose worker is gone ends with the failed jobs, at the latest when
  # the supervisor starts. From there somebody has it tried again.
  def try_again
    SolidQueue::ClaimedExecution.orphaned.fail_all_with(SolidQueue::Processes::ProcessMissingError.new)
    expect(SolidQueue::FailedExecution.sole.job.class_name).to eq('GenerationWork')
    SolidQueue::FailedExecution.find_each(&:retry)
  end

  it 'keeps names and checksums in its row, and another worker needs nothing else' do
    sent = endpoint
    note = save_note('Words of a note.')
    row = rows.sole
    expect(row.queue_name).to eq('default')
    expect(row.arguments.to_json).to include(note.id, hash_of('Words of a note.'))
    expect(row.arguments.to_json).not_to match(/Words|#{Regexp.escape(credential.access_token)}|vectors\.example/)
    run(claim(worker))
    expect(sent).to eq([['Words of a note.']])
    expect(stored(current).values.map(&:first)).to eq([hash_of('Words of a note.')])
    expect([row.reload.finished?, SolidQueue::ClaimedExecution.count]).to eq([true, 0])
  end

  it 'is written together with the change or not at all' do
    taking_part do
      Note.transaction do
        create(:note, organisation: org, project:, creator: admin, content: 'Words.')
        expect(rows.count).to eq(0)
        raise ActiveRecord::Rollback
      end
    end
    expect(rows.count).to eq(0)
  end

  it 'is taken up by the next worker when the first one went before it began' do
    sent = endpoint
    save_note('Words.')
    gone = worker
    claim(gone)
    gone.deregister
    try_again
    run(claim(worker))
    expect(sent).to eq([['Words.']])
  end

  it 'sends nothing again when it was done and nobody wrote that down' do
    sent = endpoint
    note = save_note('Words.')
    gone = worker
    run_unconfirmed(claim(gone))
    expect(filed(current)).to eq([hash_of('Words.')])
    gone.deregister
    try_again
    run(claim(worker))
    expect(sent.size).to eq(1)
    expect(filed(current)).to eq([hash_of('Words.')])
    expect(note.reload.embeddings_creation_flag).to be(true)
  end

  # Nobody knows what became of the request. The gap is there to be seen.
  { 'stopped' => ->(process) { process.deregister }, 'killed' => ->(process) { process.prune } }.each do |name, ending|
    it "does not ask again when its worker was #{name} in the middle of a request" do
      note = save_note('Words.')
      gone = worker
      cut_off(claim(gone))
      expect(wire.calls.size).to eq(1)
      ending.call(gone)
      try_again
      endpoint
      run(claim(worker))
      expect(wire.calls.size).to eq(1)
      expect([filed(current), rows.sole.finished?]).to eq([[], true])
      expect(Fragment.sole.plain_text_content).to eq('Words.')
      expect(note.reload.embeddings_creation_flag).to be_nil
    end
  end

  # It was marked, and then the database would not have it.
  it 'is still sent when it was put off right in front of the request' do
    sent = endpoint
    save_note('Words.')
    refusals = [:conflict]
    allow_any_instance_of(Embeddings::Lifecycle::Shipment).to receive(:deliver).and_wrap_original do |original, *arguments, &last_check|
      raise Embeddings::Lifecycle::Refused, refusals.pop if refusals.any?

      original.call(*arguments, &last_check)
    end
    run(claim(worker))
    expect([sent.size, rows.finished.count]).to eq([0, 1])
    SolidQueue::ScheduledExecution.update_all(scheduled_at: 1.second.ago)
    SolidQueue::ScheduledExecution.dispatch_next_batch(10)
    run(claim(worker))
    expect(sent).to eq([['Words.']])
    expect(rows.finished.count).to eq(2)
  end

  context 'with a multipart Vertex request' do
    include_context 'native access', 'google'

    it 'hands the next worker only the ids of sent fragments and resumes without a second transfer' do
      note = save_note(Array.new(100) { |i| "Part #{i} of the note." }.join(' '))
      short_token = { access_token: wire.key('short'), token_type: 'Bearer', expires_in: 1 }
      sent = native_endpoint(minting: -> { mints == 2 ? raise(Net::ReadTimeout) : short_token })
      run(claim(worker))
      fragments = note.fragments.order(:id).to_a
      expect(fragments.size).to be > 1
      expect(sent.to_a.flatten).to eq([fragments.first.plain_text_content])
      resumed = SolidQueue::ScheduledExecution.sole.job
      expect(resumed.arguments.fetch('sent_fragments')).to eq([fragments.first.id])
      expect(resumed.arguments.to_json).not_to include('of the note', wire.key('short'))

      SolidQueue::ScheduledExecution.update_all(scheduled_at: 1.second.ago)
      SolidQueue::ScheduledExecution.dispatch_next_batch(10)
      run(claim(worker))
      expect(sent.to_a.flatten).to eq(fragments.map(&:plain_text_content))
      expect(note.reload.embeddings_creation_flag).to be(true)
    end
  end

  it 'has a build that was cut off stand still until somebody settled it' do
    note_text('Words.')
    order = start(approve(kind: 'selection', package_id: publish('second').id))
    next_operation
    GenerationWork.build(order)
    gone = worker
    cut_off(claim(gone))
    gone.deregister
    try_again
    endpoint
    run(claim(worker))
    expect(wire.calls.size).to eq(1)
    expect(lifecycle.resolve.order).to have_attributes(state: 'building', inflight_batch: be_present)
    expect(lifecycle.resolve.writer.reason).to eq(:unsettled)
  end
end
