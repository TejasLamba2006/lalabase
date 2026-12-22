# frozen_string_literal: true

require 'rails_helper'
require_relative 'data_support'

# The two jobs that read a repository, with files the real walker reads.
RSpec.describe ProjectIndexerJob, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation data'

  around { |example| with_test_queue_adapter { example.run } }

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }
  let(:checkout) { Pathname.new(Dir.mktmpdir('synthetic-repository-')) }
  let(:commit) { 'a' * 40 }
  let(:looked_at) { [] }
  let(:failures) { [] }
  let(:github) { instance_double(Lalabase::Github::Client) }
  let(:repo) { create(:project_repository, project:).tap { next_operation } }
  let(:vision) { { content: 'What it is for', language: 'en' } }
  let(:capabilities) { [{ name: 'Mail', description: 'Sends mail', key_modules: [] }, { name: 'Search', description: 'Finds things', key_modules: [] }] }

  before do
    commits = -> { commit }
    allow(Lalabase::Indexer::GitCloner).to receive(:new) do
      instance_double(Lalabase::Indexer::GitCloner).tap do |cloner|
        allow(cloner).to receive(:call) { |&block| block.call(checkout) }
        allow(cloner).to receive(:cloned_commit) { commits.call }
      end
    end
    allow(Lalabase::Indexer::VisionGenerator).to receive(:new) { instance_double(Lalabase::Indexer::VisionGenerator, call: vision) }
    allow(Lalabase::Indexer::CapabilityGenerator).to receive(:new) { instance_double(Lalabase::Indexer::CapabilityGenerator, call: { capabilities: }) }
    allow(Lalabase::Github::Client).to receive(:new).and_return(github)
    # Each of them is a transaction of its own.
    allow(ProjectCapability).to receive(:create!).and_wrap_original do |method, **attributes|
      next_operation
      method.call(**attributes)
    end
    source('app/mail.rb', 'send_mail', 'keep_mail')
    source('app/search.rb', 'find')
  end

  after { checkout.rmtree }

  def source(path, *methods)
    file = checkout.join(path)
    file.dirname.mkpath
    file.write(methods.map { |name| "def #{name}\nend\n" }.join)
  end

  def participant
    seen = looked_at
    Class.new(Embeddings::Lifecycle::Participant) do
      define_method(:deliver) { |_organisation_id, type, ids| seen << [type, ids] }
    end.new(authority:, place: Embeddings::Lifecycle::Place.of(lifecycle.resolve.writer))
  end

  # The job, and then what it told, each on its own like the jobs that follow it.
  def taking_part(by = participant, &)
    next_operation
    Embeddings::SourceChanges.with(by, &)
  ensure
    work_off(by)
  end

  def work_off(by)
    while (type, ids = looked_at.shift)
      next_operation
      failures << type unless by.write(org.id, type, ids)
    end
  rescue Lalabase::Llm::Provider::Error
    failures << type
    retry
  ensure
    next_operation
  end

  def index_all = taking_part { ProjectIndexerJob.new.perform(repo) }

  def push(sha, *changed)
    allow(github).to receive(:changed_files).and_return(changed)
    taking_part { RepoReindexJob.new.perform(repo, after_sha: sha) }
  end

  def symbols = CodeSymbol.where(project_repository_id: repo.id).order(:file_path, :start_line).pluck(:name)
  def signatures = CodeSymbol.order(:id).pluck(:signature)
  def state = ProjectIndex.where(project_repository_id: repo.id).pick(:status, :last_indexed_commit)

  # Every symbol with the vector of its own signature, and no vector more.
  def expect_covered
    expect(stored(current, type: 'CodeSymbol').transform_values(&:first)).to eq(CodeSymbol.pluck(:id, :signature).to_h.transform_values { |text| hash_of(text) })
    expect([ContentEmbedding.count, EmbeddingSpace.count, AiUsage.count]).to eq([0, 0, 0])
  end

  describe 'a full run' do
    it 'writes the texts, and each vector under the generation alone' do
      sent = endpoint
      index_all
      expect(state).to eq(['ready', commit])
      expect(symbols).to eq(%w[send_mail keep_mail find])
      expect(sent.flatten).to match_array(['What it is for', 'Sends mail', 'Finds things', *signatures])
      expect_covered
      expect(stored(current, type: 'ProjectLayer4Vision').size).to eq(1)
      expect(stored(current, type: 'ProjectCapability').size).to eq(2)
      expect(ProjectIndexRun.sole).to have_attributes(status: 'ready', symbols_added: 3, commit_sha: commit)
    end

    it 'sends nothing itself: every text is stored before its vector is asked for' do
      sent = endpoint
      by = participant
      next_operation
      Embeddings::SourceChanges.with(by) { ProjectIndexerJob.new.perform(repo) }
      expect(sent).to eq([])
      expect(state).to eq(['ready', commit])
      expect(looked_at.map(&:first)).to eq(%w[ProjectLayer4Vision ProjectCapability ProjectCapability CodeSymbol])
      work_off(by)
      expect_covered
    end

    it 'replaces every symbol together with its vector on the next run' do
      endpoint
      index_all
      old = CodeSymbol.ids
      source('app/search.rb', 'find', 'find_all')
      index_all
      expect(symbols).to eq(%w[send_mail keep_mail find find_all])
      expect(CodeSymbol.where(id: old)).to be_empty
      expect_covered
    end

    it 'keeps the vision and the capabilities somebody edited' do
      endpoint
      index_all
      taking_part { ProjectLayer4Vision.sole.update!(content: 'By hand', auto_generated: false, edited_by_user: admin) }
      vision[:content] = 'Again by a model'
      index_all
      expect(ProjectLayer4Vision.sole.content).to eq('By hand')
      expect(stored(current, type: 'ProjectLayer4Vision').values).to eq([[hash_of('By hand'), 0]])
    end

    it 'keeps the last set, its commit and its vectors when the swap fails half way' do
      endpoint
      index_all
      before = [symbols, stored(current, type: 'CodeSymbol')]
      commit.replace('b' * 40)
      source('app/search.rb', *Array.new(150) { |n| "found_#{n}" })
      stub_const('Lalabase::Indexer::SymbolPersistence::SWAP_SLICE', 100)
      inserted = 0
      allow(CodeSymbol).to receive(:insert_all).and_wrap_original do |method, *args, **options|
        raise 'broken' if (inserted += 1) == 2

        method.call(*args, **options)
      end
      expect { index_all }.to raise_error('broken')
      expect(inserted).to eq(2)
      expect([symbols, stored(current, type: 'CodeSymbol')]).to eq(before)
      expect(state).to eq(['failed', 'a' * 40])
    end

    it 'keeps the texts when the endpoint fails, and does not ask twice' do
      calls = 0
      wire.on_request = lambda do |_call|
        calls += 1
        raise Errno::ECONNRESET
      end
      expect { index_all }.not_to raise_error
      expect(state).to eq(['ready', commit])
      expect(symbols.size).to eq(3)
      expect(stored(current, type: 'CodeSymbol')).to eq({})
      expect(calls).to eq(4)
      expect(failures).to eq(%w[ProjectLayer4Vision ProjectCapability ProjectCapability CodeSymbol])
    end

    it 'reads the repository without anybody to write for, and sends nothing' do
      sent = endpoint
      by = participant
      by.instance_variable_set(:@place, nil)
      taking_part(by) { ProjectIndexerJob.new.perform(repo) }
      expect(symbols.size).to eq(3)
      expect(sent).to eq([])
      expect(ContentEmbedding.count).to eq(0)
    end

    it 'stops with the marker when the AI is switched off during the run' do
      endpoint
      by = participant
      allow(Lalabase::Indexer::VisionGenerator).to receive(:new) do
        Organisation.where(id: org.id).update_all(ai_enabled: false)
        instance_double(Lalabase::Indexer::VisionGenerator, call: vision)
      end
      taking_part(by) { ProjectIndexerJob.new.perform(repo) }
      expect(ProjectIndex.sole).to have_attributes(status: 'failed', error_message: ProjectIndexerJob::AI_DISABLED_ERROR_MESSAGE)
      expect([ProjectLayer4Vision.count, CodeSymbol.count]).to eq([0, 0])
    end
  end

  describe 'a push' do
    before do
      endpoint
      index_all
    end

    it 'touches the changed files alone' do
      kept = CodeSymbol.where(file_path: 'app/mail.rb').ids
      sent = endpoint
      source('app/search.rb', 'find_all')
      push('b' * 40, { filename: 'app/search.rb', status: 'modified' })
      expect(symbols).to eq(%w[send_mail keep_mail find_all])
      expect(CodeSymbol.where(id: kept).count).to eq(2)
      expect(sent).to eq([CodeSymbol.where(name: 'find_all').pluck(:signature)])
      expect(state).to eq(['ready', 'b' * 40])
      expect_covered
    end

    it 'follows a renamed file and drops a removed one' do
      checkout.join('app/mail.rb').rename(checkout.join('app/letter.rb'))
      checkout.join('app/search.rb').delete
      push('b' * 40, { filename: 'app/letter.rb', previous_filename: 'app/mail.rb', status: 'renamed' }, { filename: 'app/search.rb', status: 'removed' })
      expect(CodeSymbol.distinct.pluck(:file_path)).to eq(['app/letter.rb'])
      expect(symbols.size).to eq(2)
      expect_covered
    end

    it 'keeps the last set and its commit when the swap fails' do
      before = [symbols, stored(current, type: 'CodeSymbol')]
      source('app/search.rb', 'find_all')
      allow(CodeSymbol).to receive(:insert_all).and_raise('broken')
      expect { push('b' * 40, { filename: 'app/search.rb', status: 'modified' }) }.to raise_error('broken')
      expect([symbols, stored(current, type: 'CodeSymbol')]).to eq(before)
      expect(state).to eq(['failed', 'a' * 40])
    end

    it 'has the symbols of a repository that moves to another project looked at again' do
      elsewhere = create(:project, organisation: org)
      sent = endpoint
      taking_part { ProjectRepository.find(repo.id).update!(project: elsewhere) }
      expect(sent.flatten).to match_array(signatures)
      expect_covered
    end
  end

  describe 'two runs of one repository' do
    before do
      endpoint
      index_all
    end

    it 'reads everything again when the difference was taken from a commit that is no longer the last one' do
      source('app/search.rb', 'of_late_push')
      allow(Lalabase::Indexer::Symbols::Walker).to receive(:new).and_wrap_original do |method, *args|
        ProjectIndex.where(project_repository_id: repo.id).update_all(last_indexed_commit: 'c' * 40)
        method.call(*args)
      end
      push('b' * 40, { filename: 'app/search.rb', status: 'modified' })
      expect(ProjectIndexerJob).to have_received(:perform_later).with(repo, trigger: 'push')
      expect(symbols).to eq(%w[send_mail keep_mail find])
      expect(state.last).to eq('c' * 40)
      expect_covered
    end

    it 'never files the symbols of one commit under another one' do
      ready = Queue.new
      release = Queue.new
      letters = { first: 'b', second: 'c' }
      allow(Lalabase::Indexer::GitCloner).to receive(:new) do
        run = current_run
        instance_double(Lalabase::Indexer::GitCloner, cloned_commit: letters.fetch(run) * 40).tap do |cloner|
          allow(cloner).to receive(:call) do |&block|
            source('app/search.rb', "of_#{run}")
            block.call(checkout)
          end
        end
      end
      hold(CodeSymbol, :insert_all, :first, ready, release)
      runs = letters.keys.map do |name|
        next_operation
        by = participant
        record = ProjectRepository.find(repo.id)
        in_thread(name) { Embeddings::SourceChanges.with(by) { ProjectIndexerJob.new.perform(record) } }.tap do
          Timeout.timeout(20) { ready.pop } if name == :first
        end
      end
      expect(waiting_statement(runs.last.last)).to include('project_indexes')
      release << true
      values_of(*runs.map(&:first))
      work_off(participant)
      expect(state).to eq(['ready', 'c' * 40])
      expect(symbols).to eq(%w[send_mail keep_mail of_second])
      expect_covered
    ensure
      stop(runs.to_a.map(&:first), runs.to_a.map(&:last), release)
    end
  end
end
