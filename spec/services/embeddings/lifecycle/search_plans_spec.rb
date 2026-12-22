# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# The statements asked here are the ones the search really sends: they are
# recorded on their way to the database, never written down a second time.
RSpec.describe Embeddings::Lifecycle::Neighbors, :ci_guard, :chat_wire, :real_transactions, :aggregate_failures do
  include_context 'generation data'

  names = { 'Fragment' => ['fragment', 'l2', '<->'], 'CodeSymbol' => ['code_symbol', 'cosine', '<=>'] }.freeze

  let(:names) { names }
  let(:tables) { %w[embedding_vectors fragments code_symbols tickets projects project_repositories] }

  def statements(&)
    seen = []
    collect = ->(*, payload) { seen << payload.values_at(:sql, :binds) if payload[:sql].include?('nn_distance') }
    ActiveSupport::Notifications.subscribed(collect, 'sql.active_record', &)
    seen
  end

  def plan_of(statement)
    sql, binds = statement
    query_plan(sql, analyze: tables, costs: false, binds:)
  end

  # Fragments of one ticket or symbols of one repository, as many as asked for.
  def stock(organisation, type, amount)
    within = create(:project, organisation:)
    owner = type == 'Fragment' ? create(:ticket, organisation:, project: within, content: nil) : create(:project_repository, project: within)
    token = SecureRandom.uuid
    Array.new(amount) do |number|
      if type == 'Fragment'
        fragment_of(owner, "Text #{number}", token:)
      else
        create(:code_symbol, project_repository: owner, signature: "def m#{number}")
      end
    end
  end

  # Close to the first axis, each with a deviation of its own, never two alike.
  def scattered(random, dims, distance)
    noise = Array.new(dims) { (random.rand - 0.5) * 0.02 }
    noise[0] = 1.0
    noise[1] = distance + (random.rand * 0.1)
    noise
  end

  # Full precision over exactly the rows that may answer, by no index.
  def exact(type, records, generation_id, query, limit)
    operator = names.fetch(type).last
    ids = records.map { |record| db.quote(record.id) }.join(',')
    db.select_values(<<~SQL.squish)
      SELECT embeddable_id FROM (SELECT embeddable_id, embedding FROM embedding_vectors
        WHERE organisation_id = #{db.quote(org.id)} AND generation_id = #{db.quote(generation_id)} AND embeddable_id IN (#{ids}) OFFSET 0) kept
      ORDER BY embedding #{operator} #{db.quote(query.to_json)}::vector LIMIT #{limit}
    SQL
  end

  # Make the planner take the ANN index although the stock is small. Whether
  # such a scan goes on once its candidates are used up is a setting whose
  # default differs between versions of pgvector (on since 1.0), so it is named.
  def through_the_index(iterative: 'off')
    db.execute("SET enable_sort = off; SET enable_seqscan = off; SET hnsw.iterative_scan = #{iterative}")
    tables.each { |table| db.execute("ANALYZE #{table}") }
    yield
  ensure
    db.execute('RESET enable_sort; RESET enable_seqscan; RESET hnsw.iterative_scan')
  end

  [768, 1024, 1536, 3072].product(names.keys).each do |dims, type|
    context "with #{type} in #{dims} dimensions" do
      let(:chosen) { publish("dims-#{dims}", dims:) }
      let(:current) { activate(package_id: chosen.id).target_generation_id }
      let(:question) { direction(0, dims:) }

      before do
        wire.dimensions = dims
        current
        answer_with(question)
      end

      it 'can be served by the index of its lane, and equals the exact order among foreign neighbours' do
        target = lifecycle.resolve.active
        random = Random.new(dims)
        own = stock(org, type, 12)
        foreign = create(:organisation, code_indexing_enabled: true)
        theirs = ActsAsTenant.with_tenant(foreign) { stock(foreign, type, 130) }
        # The same triple twice: in another organisation and in a second
        # generation of this one, both nearer than anything that may answer.
        elsewhere = generation(foreign, **target.attributes)
        earlier = generation(org, **target.attributes)
        theirs.each { |record| store_vector(record, scattered(random, dims, 0.0), generation_id: elsewhere) }
        own.each do |record|
          store_vector(record, scattered(random, dims, 0.0), generation_id: earlier)
          store_vector(record, scattered(random, dims, 0.4), generation_id: current)
        end
        permitted = own.last(6)
        scope = type.constantize.where(id: permitted.map(&:id))
        query = ask

        hits = nil
        sent = through_the_index { statements { hits = nearest(query, type:, scope:, limit: 4) } }
        first, second = sent
        name, metric, = names.fetch(type)
        expect(plan_of(first)).to include("embedding_vectors_#{name}_#{dims}_#{metric}")
        expect(plan_of(second)).not_to match(/embedding_vectors_#{name}_\d+_/)
        expect(sent.size).to eq(2)
        # Without the second statement this search would have come back short.
        expect(through_the_index { db.exec_query(first[0], 'SQL', first[1]).rows.size }).to be < 4

        expect(hits.map { |hit| hit.record.id }).to eq(exact(type, permitted, current, question, 4))
        expect(hits.map(&:distance)).to eq(hits.map(&:distance).sort)
        # A scan that goes on by itself is enough, and answers the same.
        continued = nil
        sent = through_the_index(iterative: 'strict_order') { statements { continued = nearest(query, type:, scope:, limit: 4) } }
        expect(sent.size).to eq(1)
        expect(continued.map { |hit| hit.record.id }).to eq(hits.map { |hit| hit.record.id })
        everything = nearest(query, type:, limit: 12).map { |hit| hit.record.id }
        expect(everything).to eq(exact(type, own, current, question, 12))
      end
    end
  end

  it 'asks once when the nearest candidates are enough' do
    current = activate.target_generation_id
    records = stock(org, 'Fragment', 6)
    records.each_with_index { |record, number| store_vector(record, direction(number * 10), generation_id: current) }
    answer_with(direction(0))
    query = ask
    hits = nil
    sent = through_the_index { statements { hits = nearest(query, limit: 3) } }
    expect(sent.size).to eq(1)
    expect(hits.map { |hit| hit.record.id }).to eq(records.first(3).map(&:id))
  end
end
