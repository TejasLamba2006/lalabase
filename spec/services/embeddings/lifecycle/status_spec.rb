# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'

RSpec.describe Embeddings::Lifecycle::Status, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  before { scan_batches_apart }

  def status(of = lifecycle)
    next_operation
    of.status
  end

  def stock(held, type: 'Fragment') = held.stock.fetch(type).to_h

  # Every table a piece of work would leave a trace in.
  def traces
    tables = %w[embedding_generations embedding_transitions embedding_vectors content_embeddings embedding_spaces solid_queue_jobs ai_usages]
    db.select_rows("SELECT #{tables.map { |table| "(SELECT md5(string_agg(t::text, ',' ORDER BY t::text)) FROM #{table} t)" }.join(', ')}").sole
  end

  it 'names the proposal and the reasons while nothing was ever activated' do
    note_text('Words.')
    report = status
    expect(report).to have_attributes(activation_id: nil, current: nil, approved: nil, order: nil, action: :initial, gap: false, retained: [])
    expect(report.proposal).to eq(provider: 'openai_compatible', model: 'first', dims: 1536, profile: 'v1:native')
    expect(report.blocked).to eq(reader: :local, writer: :no_activation, build: :not_started)
  end

  describe 'of an active generation and the target of an order' do
    let!(:activation) { activate }
    let(:current) { activation.target_generation_id }
    let(:order) { start(approve(kind: 'selection', package_id: publish('second').id)) }
    let(:target) { order.target_generation_id }

    it 'tells what stands there, what may stand there and what a search gets' do
      valid, stale, _missing, closed, gone = %w[valid stale missing closed gone].map { |text| note_text(text) }
      store_vector(valid, direction(0), generation_id: current)
      store_vector(stale, direction(0), generation_id: current, text: 'before')
      [closed, gone].each { |part| store_vector(part, direction(0), generation_id: current) }
      Fragment.where(id: gone.id).delete_all
      Note.where(id: closed.fragmentable_id).update_all(create_embeddings: false)

      report = status
      expect(report.current).to have_attributes(id: current, model: 'first', dims: 1536)
      expect(stock(report.current)).to eq(expected: 3, held: 4, permitted: 1, readable: 1, stale: 1, missing: 1, surplus: 2)
      expect(stock(report.current, type: 'CodeSymbol').values.uniq).to eq([0])
      expect(report.blocked).to eq(reader: nil, writer: nil, build: :not_started)
    end

    it 'counts each generation by itself, also for the same input' do
      parts = %w[one two].map { |text| note_text(text) }
      parts.each { |part| store_vector(part, direction(0), generation_id: current) }
      store_vector(parts.first, direction(0), generation_id: target)

      report = status
      expect(report).to have_attributes(activation_id: activation.id, order: have_attributes(id: order.id, state: 'building'))
      expect(report.approved).to have_attributes(id: target, model: 'second')
      expect(stock(report.current)).to include(expected: 2, held: 2, permitted: 2, readable: 2, missing: 0)
      expect(stock(report.approved)).to include(expected: 2, held: 1, permitted: 1, readable: 0, missing: 1)
      expect(report.retained).to eq([])
    end

    it 'keeps a proposal apart from what was approved' do
      order
      org.update!(ai_package: publish('third', dims: 3072))
      report = status
      expect([report.current.model, report.approved.model, report.proposal[:model], report.proposal[:dims]]).to eq(['first', 'second', 'third', 3072])
      org.update!(ai_enabled: false)
      expect(status).to have_attributes(proposal_error: nil, blocked: { reader: :ai_disabled, writer: :ai_disabled, build: :ai_disabled })
    end

    it 'has nothing readable while the way is closed, whatever stands there' do
      store_vector(note_text('one'), direction(0), generation_id: current)
      org.update!(ai_enabled: false)
      expect(stock(status.current)).to include(held: 1, permitted: 1, readable: 0)
      org.update!(ai_enabled: true)
      start(approve(kind: 'selection', package_id: publish('second').id, keep_source: false))
      report = status
      expect(report.blocked[:reader]).to eq(:source_withdrawn)
      expect(stock(report.current)).to include(held: 1, permitted: 1, readable: 0)
    end

    it 'says why nothing is written' do
      reserved = step(:reserve, order, units: 0)
      expect(status).to have_attributes(action: :settle, blocked: { reader: nil, writer: :unsettled, build: :unsettled })
      paused = step(:pause, step(:settle, reserved, batch_id: reserved.inflight_batch['id']), reason: 'provider')
      expect(status).to have_attributes(action: :resume, gap: true, order: have_attributes(state: 'paused', reason: 'provider'),
                                        blocked: { reader: nil, writer: :paused, build: :paused })
      step(:abort, paused, reason: 'operator')
      expect(status).to have_attributes(approved: nil, order: nil, gap: true)
    end

    it 'names what cannot be judged, once per source and with its reason' do
      create(:note, organisation: org, project:, creator: admin, content: 'No fragment yet.')
      torn = create(:note, organisation: org, project:, creator: admin, content: 'Two versions.')
      2.times { |n| fragment_of(torn, "half #{n}") }
      ProjectLayer4Vision.insert_all!([{ organisation_id: org.id, project_id: project.id, content: '', created_at: Time.current, updated_at: Time.current }])
      create(:document, organisation: org, project:).update_columns(current_version_id: nil)
      report = status
      expect(report.unresolved).to eq('Note' => { missing_fragments: 1, mixed_versions: 1 }, 'ProjectLayer4Vision' => { missing_project_text: 1 })
      expect(report.findings).to eq(document_head_missing: 1)
      expect(stock(report.current)).to include(expected: 0)
    end

    it 'shows what an earlier generation still holds, and whether it may go' do
      part = note_text('one')
      store_vector(part, direction(0), generation_id: current)
      cancelled = order
      store_vector(part, direction(0), generation_id: target)
      step(:abort, cancelled, reason: 'operator')
      expect(status.retained.map(&:to_h)).to eq([{ id: target, rows: 1, disposable: true }])

      third = start(approve(kind: 'selection', package_id: publish('third').id))
      store_vector(part, direction(0), generation_id: third.target_generation_id)
      complete(ready(third))
      report = status
      expect(stock(report.current)).to include(held: 1, readable: 1)
      expect(report.retained.map(&:to_h)).to contain_exactly({ id: target, rows: 1, disposable: true }, { id: current, rows: 1, disposable: false })
    end

    it 'sees one organisation, and needs no permission to look' do
      store_vector(note_text('one'), direction(0), generation_id: current)
      other = create(:organisation)
      foreign = status(Embeddings::Lifecycle.new(organisation_id: other.id))
      expect(foreign).to have_attributes(current: nil, approved: nil, unresolved: {}, findings: {}, retained: [])
      report = status(Embeddings::Lifecycle.new(organisation_id: org.id))
      expect(report.blocked).to eq(reader: :unknown, writer: :unknown, build: :not_started)
      expect(stock(report.current)).to include(held: 1, permitted: 1, readable: 0)
    end

    it 'starts nothing, sends nothing and tells no text, address or key' do
      store_vector(note_text('Confidential words.'), direction(0), generation_id: current)
      note_text('Missing words.')
      order
      before = traces
      log = StringIO.new
      allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log))
      output = status.inspect + log.string
      expect(traces).to eq(before)
      expect([wire.calls.size, enqueued_jobs.size]).to eq([0, 0])
      expect(output).not_to match(/words|vectors\.example|#{Regexp.escape(credential.access_token)}|0\.0, 0\.0/i)
    end

    it 'reads a larger stock in batches and never a vector' do
      now = Time.current
      rows = Array.new(250) { |n| { organisation_id: org.id, project_id: project.id, name: "n#{n}", description: "text #{n}", created_at: now, updated_at: now } }
      ProjectCapability.insert_all!(rows)
      db.execute(<<~SQL.squish)
        INSERT INTO embedding_vectors (organisation_id, generation_id, embeddable_type, embeddable_id, embedding_dims, embedding, source_hash, embedded_at)
        SELECT organisation_id, '#{current}', 'ProjectCapability', id, 1536, (SELECT array_agg(1.0) FROM generate_series(1, 1536))::vector,
               #{Embeddings::OrganisationReindexer.source_hash_expression(ProjectCapability).to_sql}, now() FROM project_capabilities
      SQL
      order
      statements = capture_sql { expect(stock(status.current, type: 'ProjectCapability')).to include(expected: 250, permitted: 250, readable: 250) }
      reads = statements.grep(/FROM "embedding_vectors" WHERE.*"embeddable_id"/)
      expect(reads.size).to eq(3)
      expect(statements.grep(/embedding_vectors"\."embedding"|embedding_vectors"?\.\*/)).to eq([])
    end
  end
end
