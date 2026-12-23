# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

RSpec.describe Embeddings::Lifecycle::SearchIndex, :ci_guard, :real_transactions, :chat_wire, :aggregate_failures do
  include_context 'generation data'

  let(:activation) { activate }
  let(:current) { activation.target_generation_id }

  before do
    activation
    answer_with(direction(0))
  end

  def ids(hits)
    hits.map { |hit| hit.record.id }
  end

  def other_organisation
    foreign = create(:organisation, code_indexing_enabled: true)
    ActsAsTenant.with_tenant(foreign) { yield foreign, create(:project, organisation: foreign) }
  end

  describe 'where a hit comes from' do
    it 'reads the activated generation only, although others repeat its triple and its sources' do
      near = ticket_text('near')
      far = ticket_text('far')
      store_vector(near, direction(10), generation_id: current)
      store_vector(far, direction(40), generation_id: current)
      stored = lifecycle.resolve.active
      twin = generation(org, **stored.attributes)
      store_vector(far, direction(0), generation_id: twin)
      create(:content_embedding, organisation: org, embeddable: far, embedding: direction(0), embedding_provider: stored.provider,
                                 embedding_model: stored.model, embedding_dims: stored.dims)
      theirs = other_organisation do |foreign, elsewhere|
        text = ticket_text('near', in_project: elsewhere)
        store_vector(text, direction(0), generation_id: generation(foreign, **stored.attributes))
        text
      end

      hits = nearest(ask, with_vectors: true)
      expect(ids(hits)).to eq([near.id, far.id])
      expect(ids(hits)).not_to include(theirs.id)
      expect(hits.last.vector[0, 3]).to match([be_within(1e-6).of(Math.cos(40 * Math::PI / 180)), be_within(1e-6).of(Math.sin(40 * Math::PI / 180)), 0])
      expect(hits.map(&:distance)).to eq(hits.map(&:distance).sort)
      expect(hits).to be_an(Array)
    end

    it 'asks nobody but the database for a stock query' do
      store_vector(ticket_text('near'), direction(10), generation_id: current)
      query = ask
      expect { nearest(query) }.not_to(change { wire.calls.size })
      expect(wire.calls.size).to eq(1)
      expect(AiUsage.count).to be_zero
    end
  end

  describe 'the query' do
    let!(:text) { ticket_text('near').tap { |record| store_vector(record, direction(10), generation_id: current) } }

    it 'is bound to the index that issued it' do
      query = ask
      expect(ids(nearest(query))).to eq([text.id])
      expect(query.inspect).not_to include('0.')

      array = query.to_a
      rebuilt = query.class.new(values: array)
      marked = Lalabase::QueryEmbedding::Vector.new(array, 'synthetic')
      [array, marked, rebuilt, query.dup, query.clone].each { |copy| access_changed { nearest(copy) } }
      access_changed { nearest(query, from: search_index) }
      access_changed { index.vectors(embeddable_type: 'Fragment', organisation: org, ids: [text.id], query_vector: array) }
    end

    it 'survives a rotation of the same binding and ends with its activation' do
      query = ask
      credential.update!(access_token: wire.key('second'))
      authority.attest(package, wire.key('second'), account:)
      expect(ids(nearest(query))).to eq([text.id])

      second = publish('second')
      following = switch_to({ text => direction(70) }, kind: 'selection', package_id: second.id, keep_source: true)
      expect(following.target_generation_id).not_to eq(current)
      access_changed { nearest(query) }
      expect(nearest(ask).sole.distance).to be > 1

      returned = activate(**returning(activation))
      expect(returned.target_generation_id).to eq(current)
      expect(returned.id).not_to eq(activation.id)
      access_changed { nearest(query) }
      expect(ids(nearest(ask))).to eq([text.id])
    end

    it 'ends when the account behind the access is no longer attested' do
      query = ask
      credential.update!(access_token: wire.key('unknown'))
      access_changed { nearest(query) }
      access_changed { ask }
      expect(wire.calls.size).to eq(1)
    end

    it 'refuses an answer of the wrong size, with gaps or without numbers' do
      nan = direction(0).tap { |vector| vector[3] = nil }
      words = direction(0).tap { |vector| vector[3] = 'NaN' }
      [direction(0, dims: 768), nan, words, []].each do |vector|
        answer_with(vector)
        refused_as(Lalabase::Llm::Provider::Error) { ask }
      end
    end

    it 'cuts the text where the standard search cuts it' do
      seen = nil
      allow(wire).to receive(:handle).and_wrap_original do |method, host, request|
        seen = JSON.parse(request.body).fetch('input')
        method.call(host, request)
      end
      index.embed('x' * 9000, org)
      expect(seen.length).to eq(Lalabase::QueryEmbedding::MAX_QUERY_LENGTH)
    end

    it 'names the states the readers know and never another organisation' do
      query = ask
      foreign = create(:organisation)
      access_changed { index.embed('question', foreign) }
      access_changed { index.nearest(embeddable_type: 'Fragment', organisation: foreign, query_vector: query, limit: 1) }
      expect { index.embed('question', org, provider: Object.new) }.to raise_error(ArgumentError)

      org.update!(ai_enabled: false)
      refused_as(Lalabase::Llm::AiDisabledError) { ask }
      access_changed { nearest(query) }
      unused = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
      empty = described_class::SearchIndex.new(organisation_id: unused.id, authority: GenerationGrants.new(unused))
      refused_as(Lalabase::Llm::Factory::MissingCredentialError, :not_configured) { empty.embed('question', unused) }
      expect(wire.calls.size).to eq(1)
    end
  end

  describe 'sources that may not answer' do
    let(:ticket) { create(:ticket, organisation: org, project:, content: nil) }
    let(:post) { create(:post, organisation: org, ticket:) }
    let(:meeting) { create(:meeting, organisation: org, project:, create_embeddings: true) }
    let(:document) { create(:document, organisation: org, project:) }
    let(:version) { create(:document_version, organisation: org, document:).tap { |row| document.update!(current_version: row) } }
    let(:page) { create(:documentation_page, documentation_set: create(:documentation_set, project:)) }
    let(:repo) { create(:project_repository, project:) }

    # Each owner with the change that takes its release, spelled without any
    # callback: the statement alone has to notice.
    {
      'Note' => [-> { create(:note, organisation: org, project:, create_embeddings: true) }, { create_embeddings: false }],
      'Post' => [-> { post }, { create_embeddings: false }],
      'Ticket' => [-> { ticket }, { organisation_id: :foreign }],
      'DocumentVersion' => [-> { version }, { create_embeddings: false }],
      'DocumentationPage' => [-> { page }, { removed_at: Time.zone.local(2026, 1, 1) }],
      'Meeting' => [-> { meeting }, { create_embeddings: false }],
      'MeetingAnalysis' => [-> { create(:meeting_analysis, :published, meeting:, include_in_search: true) }, { is_private: true }],
      'TicketDocument' => [-> { create(:ticket_document, organisation: org, ticket:, plain_text_version: 'Text') }, { plain_text_version: " \n" }],
      'PostDocument' => [-> { create(:post_document, organisation: org, post:, plain_text_version: 'Text') }, { create_embeddings: false }]
    }.each do |type, (build, change)|
      it "answers from a #{type} until its release ends" do
        owner = instance_exec(&build)
        text = fragment_of(owner)
        store_vector(text, direction(10), generation_id: current)
        query = ask
        expect(ids(nearest(query))).to eq([text.id])

        change = { organisation_id: create(:organisation).id } if change.value?(:foreign)
        owner.update_columns(change)
        expect(nearest(query)).to be_empty
      end
    end

    it 'covers every registered owner in the examples above' do
      expect(Embeddings::ContentTypes.entries.map(&:model_name))
        .to match_array(%w[Note Post Ticket DocumentVersion DocumentationPage Meeting MeetingAnalysis TicketDocument PostDocument])
    end

    it 'notices a file of a comment that became private and a document that moved on' do
      private_file = fragment_of(create(:post_document, organisation: org, post:, plain_text_version: 'Text'))
      own_text = fragment_of(post)
      old = fragment_of(version)
      [private_file, own_text, old].each { |text| store_vector(text, direction(10), generation_id: current) }
      query = ask
      expect(ids(nearest(query))).to contain_exactly(private_file.id, own_text.id, old.id)

      post.update_columns(is_private: true)
      document.update_columns(current_version_id: create(:document_version, organisation: org, document:).id)
      expect(ids(nearest(query))).to eq([own_text.id])
    end

    it 'drops a changed text, a mixed version, an orphan and a parent in another organisation' do
      changed, mixed, orphan, moved = %w[changed mixed orphan moved].map { |text| ticket_text(text) }
      kept = ticket_text('kept')
      [changed, mixed, orphan, moved].each { |text| store_vector(text, direction(5), generation_id: current) }
      store_vector(kept, direction(60), generation_id: current)
      query = ask
      expect(nearest(query).size).to eq(5)

      changed.update_columns(plain_text_content: 'another text')
      create(:fragment, organisation: org, fragmentable: mixed.fragmentable, plain_text_content: 'more', version_token: SecureRandom.uuid)
      orphan.update_columns(fragmentable_id: SecureRandom.uuid)
      moved.fragmentable.update_columns(project_id: other_organisation { |_foreign, elsewhere| elsewhere }.id)
      expect(ids(nearest(query, limit: 1))).to eq([kept.id])
    end

    it 'keeps symbols, capabilities and visions inside their scope and closes them with the code release' do
      near = create(:code_symbol, project_repository: repo, signature: 'def near')
      far = create(:code_symbol, project_repository: repo, signature: 'def far')
      outside = create(:code_symbol, project_repository: create(:project_repository, project:), signature: 'def outside')
      capabilities = %w[one two].map { |text| create(:project_capability, project:, description: text) }
      vision = create(:project_layer4_vision, project:)
      # Cosine does not see the length, a Euclidean order would.
      store_vector(near, direction(10).map { |value| value * 9 }, generation_id: current)
      store_vector(far, direction(20), generation_id: current)
      store_vector(outside, direction(0), generation_id: current)
      store_vector(capabilities.first, direction(30), generation_id: current)
      store_vector(capabilities.last, direction(20).map { |value| value * 9 }, generation_id: current)
      store_vector(vision, direction(20), generation_id: current)
      query = ask
      scope = CodeSymbol.where(project_repository_id: repo.id)
      expect(ids(nearest(query, type: 'CodeSymbol', scope:))).to eq([near.id, far.id])
      expect(CodeSymbol.semantic_search(organisation: org, repo_ids: [repo.id], embedding: query, limit: 1, search_index: index)).to eq([near])
      expect(ids(nearest(query, type: 'ProjectCapability'))).to eq(capabilities.reverse.map(&:id))
      expect(ids(nearest(query, type: 'ProjectLayer4Vision'))).to eq([vision.id])

      org.update!(code_indexing_enabled: false)
      %w[CodeSymbol ProjectCapability ProjectLayer4Vision].each { |type| expect(nearest(query, type:)).to be_empty }
    end
  end

  describe 'between the calls' do
    let!(:near) { ticket_text('near').tap { |record| store_vector(record, direction(10), generation_id: current) } }
    let!(:words) { ticket_text('words').tap { |record| store_vector(record, direction(80), generation_id: current) } }
    let(:bare) { ticket_text('no vector') }

    def vectors(query, *records)
      next_operation
      index.vectors(embeddable_type: 'Fragment', organisation: org, ids: records.map(&:id), query_vector: query)
    end

    it 'hands out full vectors by id and refuses once a hit of the same query was withdrawn' do
      query = ask
      expect(ids(nearest(query, limit: 1))).to eq([near.id])
      found = vectors(query, near, words, bare)
      expect(found.keys).to contain_exactly(near.id, words.id)
      expect(found.fetch(near.id).size).to eq(1536)

      words.fragmentable.update_columns(project_id: other_organisation { |_foreign, elsewhere| elsewhere }.id)
      expect(vectors(query, near, words).keys).to eq([near.id])
      near.update_columns(plain_text_content: 'another text')
      access_changed { vectors(query, near, words) }
    end

    it 'checks the rows again after they were loaded' do
      query = ask
      neighbors = described_class::Neighbors
      allow(neighbors).to receive(:call).and_wrap_original do |method, **options|
        method.call(**options).tap do
          Thread.new { ApplicationRecord.connection_pool.with_connection { |other| other.execute("UPDATE fragments SET plain_text_content = 'new' WHERE id = #{other.quote(near.id)}") } }.join
        end
      end
      expect(ids(nearest(query))).to eq([words.id])
    end

    context 'when the text and its vector are replaced under the same id' do
      let!(:capability) do
        create(:project_capability, project:, description: 'old').tap { |record| store_vector(record, direction(10), generation_id: current) }
      end

      def replace_capability
        participant = described_class::Participant.new(authority:)
        Embeddings::SourceChanges.with(participant) { ProjectCapability.find(capability.id).update!(description: 'new') }
        described_class::Writer.call(organisation_id: org.id, authority:, type: 'ProjectCapability', ids: [capability.id])
      end

      def replace_after(target)
        allow(target).to receive(:call).and_wrap_original do |original, **options|
          original.call(**options).tap do
            allow(target).to receive(:call).and_call_original
            writer, = in_thread(:replace, tenant: org) { replace_capability }
            expect(values_of(writer).sole).to eq([capability.id])
          end
        end
      end

      it 'drops the previous text when confirming the hits' do
        query = ask
        replace_after(described_class::Neighbors)
        expect(nearest(query, type: 'ProjectCapability').map { |hit| hit.record.description }).to be_empty
        expect(stored(current, type: 'ProjectCapability').fetch(capability.id).first).to eq(hash_of('new'))
      end

      it 'does not combine an earlier hit with its replacement vector' do
        query = ask
        expect(ids(nearest(query, type: 'ProjectCapability'))).to eq([capability.id])
        next_operation
        expect(replace_capability).to eq([capability.id])
        next_operation
        access_changed { index.vectors(embeddable_type: 'ProjectCapability', organisation: org, ids: [capability.id], query_vector: query) }
      end

      it 'does not let a second lookup replace the text already shown for the same query' do
        query = ask
        2.times do
          expect(nearest(query, type: 'ProjectCapability').sole.record.description).to eq('old')
        end
        next_operation
        expect(replace_capability).to eq([capability.id])

        access_changed { nearest(query, type: 'ProjectCapability', with_vectors: true) }
        next_operation
        access_changed { index.vectors(embeddable_type: 'ProjectCapability', organisation: org, ids: [capability.id], query_vector: query) }
        expect(nearest(ask, type: 'ProjectCapability').sole.record.description).to eq('new')
      end

      it 'drops a vector replaced between both reads even for a record found by words alone' do
        query = ask
        next_operation
        replace_after(described_class::Readable)
        expect(index.vectors(embeddable_type: 'ProjectCapability', organisation: org, ids: [capability.id], query_vector: query).keys).to be_empty
      end
    end

    it 'tells a complete scope from one with an unseen source' do
      query = ask
      scope = Fragment.where(fragmentable_type: 'Ticket')
      covered = -> { index.covers?(embeddable_type: 'Fragment', organisation: org, query_vector: query, scope:) }
      expect(covered.call).to be(true)
      bare
      expect(covered.call).to be(false)
    end

    it 'does not take a record that was never cut into fragments for compared' do
      store_vector(ticket_text('held'), direction(10), generation_id: current)
      query = ask
      scope = Fragment.where(fragmentable_type: 'Ticket')
      covered = ->(owners) { index.covers?(embeddable_type: 'Fragment', organisation: org, query_vector: query, scope:, owners:) }
      held = Ticket.where(id: Fragment.select(:fragmentable_id))
      expect(covered.call(held)).to be(true)
      create(:ticket, organisation: org, project:, content: nil)
      other_organisation { |foreign, elsewhere| create(:ticket, organisation: foreign, project: elsewhere, content: nil) }
      expect(covered.call(held)).to be(true)
      expect(covered.call(Ticket.all)).to be(false)
    end
  end
end
