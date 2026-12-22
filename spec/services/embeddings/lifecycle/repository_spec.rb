# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'

# The two jobs that read a repository, with files the real walker reads.
RSpec.describe ProjectIndexerJob, :aggregate_failures, :chat_wire, :ci_guard, :real_transactions do
  include_context 'generation work'

  let!(:activation) { activate }
  let(:current) { activation.target_generation_id }
  let(:checkout) { Pathname.new(Dir.mktmpdir('synthetic-repository-')) }
  let(:commit) { 'a' * 40 }
  let(:github) { instance_double(Lalabase::Github::Client) }
  let!(:repo) { create(:project_repository, project:).tap { next_operation } }
  let(:vision) { { content: 'What it is for', language: 'en' } }
  let(:unreachable) { [] }
  let(:capabilities) { [{ name: 'Mail', description: 'Sends mail', key_modules: [] }, { name: 'Search', description: 'Finds things', key_modules: [] }] }

  before do
    commits = -> { commit }
    allow(Lalabase::Indexer::GitCloner).to receive(:new) do
      instance_double(Lalabase::Indexer::GitCloner).tap do |cloner|
        allow(cloner).to receive(:call) { |&block| unreachable.any? ? raise('the host does not answer') : block.call(checkout) }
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

  # Each run comes out of the queue, and so does everything it brings along.
  def pass_on(job, record = repo, **arguments)
    taking_part { Embeddings::SourceChanges.pass_on(job, record, **arguments) }
    work_off
  end

  def index_all = pass_on(ProjectIndexerJob)

  def push(sha, *changed)
    allow(github).to receive(:changed_files).and_return(changed)
    pass_on(RepoReindexJob, after_sha: sha)
  end

  # A person asks for it, and the host names this commit.
  def reindex(sha, *changed)
    allow(github).to receive_messages(latest_commit_sha: sha, changed_files: changed)
    pass_on(RepoReindexJob, trigger: 'manual', triggered_by_user_id: admin.id)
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
      taking_part { ProjectIndexerJob.new.perform(repo) }
      expect(sent).to eq([])
      expect(state).to eq(['ready', commit])
      expect(messages.map { |message| [message['type'], message['inputs'].size] }).to eq([['ProjectLayer4Vision', 1], *[['ProjectCapability', 1]] * 2, ['CodeSymbol', 3]])
      work_off
      expect_covered
    end

    it 'puts no symbol into the queue again that has its vector' do
      endpoint
      index_all
      CodeSymbol.find_by!(name: 'find').then { |symbol| Embeddings::Lifecycle::Vector.where(organisation_id: org.id, embeddable_id: symbol.id).delete_all }
      taking_part { ProjectIndexerJob.new.perform(ProjectRepository.find(repo.id)) }
      asked = messages.select { |message| message['type'] == 'CodeSymbol' }.flat_map { |message| message['inputs'].map(&:first) }
      expect(CodeSymbol.where(id: asked).pluck(:name)).to eq(['find'])
    end

    it 'packs a few gaps in many symbols together' do
      endpoint
      source('app/search.rb', *Array.new(8) { |n| "find_#{n}" })
      index_all
      gaps = CodeSymbol.order(:id).ids.values_at(0, 4, 9)
      Embeddings::Lifecycle::Vector.where(organisation_id: org.id, embeddable_id: gaps).delete_all
      stub_const('Embeddings::Lifecycle::Dispatch::ROOM', 2)
      taking_part { ProjectIndexerJob.new.perform(ProjectRepository.find(repo.id)) }
      expect(messages.map { |message| message['inputs'].map(&:first) }).to eq([gaps.first(2), gaps.last(1)])
    end

    it 'replaces what changed since the last run, and asks for nothing that is there' do
      sent = endpoint
      index_all
      old = CodeSymbol.pluck(:name, :id).to_h
      sent.clear
      index_all
      expect([sent, CodeSymbol.pluck(:name, :id).to_h]).to eq([[], old])
      source('app/search.rb', 'found', 'find', 'find')
      index_all
      expect(symbols).to eq(%w[send_mail keep_mail found find find])
      expect(CodeSymbol.where(id: old.values).pluck(:name)).to match_array(%w[send_mail keep_mail])
      expect(sent).to eq([CodeSymbol.where.not(id: old.values).order(:id).pluck(:signature)])
      expect_covered
    end

    it 'keeps the vision and the capabilities somebody edited' do
      endpoint
      index_all
      taking_part { ProjectLayer4Vision.sole.update!(content: 'By hand', auto_generated: false, edited_by_user: admin) }
      work_off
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
      expect(queued).to eq([])
    end

    it 'brings what was put off until nobody waited any more along with the next good run' do
      sent = endpoint
      taking_part { ProjectIndexerJob.new.perform(repo) }
      unreachable << true
      expect { taking_part { ProjectIndexerJob.new.perform(ProjectRepository.find(repo.id)) } }.to raise_error('the host does not answer')
      work_off
      texts = signatures
      expect([texts.size, state.first, stored(current, type: 'CodeSymbol'), sent.flatten & texts]).to eq([3, 'failed', {}, []])
      unreachable.clear
      index_all
      expect(sent.flatten.tally.slice(*texts)).to eq(texts.index_with(1))
      expect_covered
    end

    it 'asks once more for what a request without an answer left open, when somebody has the files read again' do
      wire.on_request = ->(_call) { raise Errno::ECONNRESET }
      index_all
      sent = endpoint
      index_all
      expect(sent.flatten).to match_array(['What it is for', 'Sends mail', 'Finds things', *signatures])
      expect_covered
      index_all
      expect(sent.flatten.size).to eq(6)
    end

    it 'reads the repository without anybody to write for, and sends nothing' do
      sent = endpoint
      taking_part(jobs: nil) { ProjectIndexerJob.new.perform(repo) }
      expect(symbols.size).to eq(3)
      expect([sent, queued(GenerationWork), ContentEmbedding.count]).to eq([[], [], 0])
    end

    it 'stops with the marker when the AI is switched off during the run' do
      sent = endpoint
      allow(Lalabase::Indexer::VisionGenerator).to receive(:new) do
        Organisation.where(id: org.id).update_all(ai_enabled: false)
        instance_double(Lalabase::Indexer::VisionGenerator, call: vision)
      end
      index_all
      expect(sent).to eq([])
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

    it 'asks for nothing when there is no difference, and moves the commit on' do
      sent = endpoint
      push('b' * 40)
      expect(state).to eq(['ready', 'b' * 40])
      reindex('c' * 40)
      expect(state).to eq(['ready', 'c' * 40])
      expect(sent).to eq([])
      expect(ProjectIndexRun.order(:created_at).pluck(:trigger, :status, :files_count).last).to eq(['manual', 'ready', 0])
    end

    it 'has the symbols of a repository that moves to another project looked at again' do
      elsewhere = create(:project, organisation: org)
      sent = endpoint
      taking_part { ProjectRepository.find(repo.id).update!(project: elsewhere) }
      work_off
      expect(sent.flatten).to match_array(signatures)
      expect_covered
    end
  end

  # A repository that is indexed is read in differences from then on.
  describe 'what an earlier run was left without' do
    let(:texts) { ['What it is for', 'Sends mail', 'Finds things'] }

    before do
      wire.on_request = ->(_call) { raise Errno::ECONNRESET }
      index_all
      expect([state, db.select_value('SELECT COUNT(*) FROM embedding_vectors')]).to eq([['ready', commit], 0])
      next_operation
    end

    it 'is asked for again by a person who has nothing new to read' do
      sent = endpoint
      reindex(commit)
      expect(sent.flatten).to match_array([*texts, *signatures])
      expect_covered
      reindex(commit)
      expect(sent.flatten.size).to eq(6)
    end

    it 'is asked for again by a push without a difference' do
      sent = endpoint
      push('b' * 40)
      expect(sent.flatten).to match_array([*texts, *signatures])
      expect_covered
    end

    it 'is asked for again by a push that changes another file' do
      sent = endpoint
      source('app/search.rb', 'find_all')
      push('b' * 40, { filename: 'app/search.rb', status: 'modified' })
      expect(symbols).to eq(%w[send_mail keep_mail find_all])
      expect(sent.flatten).to match_array([*texts, *signatures])
      expect_covered
    end

    it 'is asked for again by the push after one that failed' do
      unreachable << true
      expect { push('b' * 40, { filename: 'app/search.rb', status: 'modified' }) }.to raise_error('the host does not answer')
      expect(state).to eq(['failed', commit])
      unreachable.clear
      endpoint
      source('app/search.rb', 'find_all')
      push('c' * 40, { filename: 'app/search.rb', status: 'modified' })
      expect(state).to eq(['ready', 'c' * 40])
      expect_covered
    end
  end

  # An order was approved for what it counted, and one worker carries it out.
  describe 'a run while another generation is being built' do
    let(:second) { publish('second') }
    let(:target) { @order.target_generation_id }
    let(:texts) { ['What it is for', 'Sends mail', 'Finds things'] }

    before do
      scan_batches_apart
      endpoint
      index_all
      next_operation
      org.update!(ai_package: second)
      next_operation
      @order = start(approve(kind: 'selection', package_id: second.id))
      next_operation
    end

    def build
      next_operation
      Embeddings::Lifecycle::Build.call(organisation_id: org.id, authority:, place: Embeddings::Lifecycle::Place.for(@order))
    end

    it 'leaves everything that is missing there to the build' do
      sent = endpoint
      push('b' * 40)
      next_operation
      reindex('c' * 40)
      expect([sent, queued, state]).to eq([[], [], ['ready', 'c' * 40]])
      build
      expect(sent.flatten).to match_array([*texts, *signatures])
    end

    it 'brings along what it changed, and nothing else' do
      sent = endpoint
      source('app/search.rb', 'find_all')
      push('b' * 40, { filename: 'app/search.rb', status: 'modified' })
      changed = CodeSymbol.where(name: 'find_all').pluck(:signature)
      expect(sent).to eq([changed])
      expect(filed(target, type: 'CodeSymbol')).to eq(changed.map { |text| hash_of(text) })
      build
      expect(sent.flatten.tally).to eq([*texts, *signatures].index_with(1))
    end

    it 'brings along what a full run changed, and no symbol that stayed' do
      sent = endpoint
      source('app/search.rb', 'find_all')
      index_all
      expect(sent).to eq([CodeSymbol.where(name: 'find_all').pluck(:signature)])
    end

    it 'leaves it to the build that is paused as well' do
      step(:pause, @order, reason: 'operator')
      allow(github).to receive(:changed_files).and_return([])
      taking_part { RepoReindexJob.new.perform(ProjectRepository.find(repo.id), after_sha: 'b' * 40) }
      expect([messages, state]).to eq([[], ['ready', 'b' * 40]])
    end

    it 'stops the handover for symbols that were being read when the build came by, until it is run again' do
      sent = endpoint
      ProjectIndex.where(project_repository_id: repo.id).update_all(status: 'indexing')
      build
      expect(sent.flatten).to match_array(texts)
      sent.clear
      index_all
      expect([sent, state.first]).to eq([[], 'ready'])
      expect_refusal(:incomplete) { ready(@order) }
      build
      expect(sent.flatten).to match_array(signatures)
      expect(complete(ready(@order))).to be_present
    end

    it 'asks for what is left once the other generation serves' do
      complete(ready(build))
      found = CodeSymbol.where(name: 'find')
      Embeddings::Lifecycle::Vector.where(organisation_id: org.id, generation_id: target, embeddable_id: found.ids).delete_all
      sent = endpoint
      push('b' * 40)
      expect(sent).to eq([found.pluck(:signature)])
    end
  end

  describe 'what the queue gets' do
    it 'is one message for a repository that is connected, after the commit' do
      connected = nil
      taking_part do
        ProjectRepository.transaction do
          connected = create(:project_repository, project:, connected_by_user: admin)
          expect(messages).to eq([])
        end
      end
      expect(messages).to eq([{ 'v' => 1, 'organisation_id' => org.id, 'role' => 'local', 'activation_id' => nil, 'generation_id' => nil, 'order_id' => nil,
                                'attempt' => nil, 'work' => 'index', 'type' => 'ProjectRepository', 'inputs' => [[connected.id, nil]],
                                'options' => { 'trigger' => 'initial', 'user_id' => nil } }])
      expect(queued.pluck('job_class', 'queue_name')).to eq([%w[GenerationWork indexing]])
      expect(ProjectIndexerJob).not_to have_received(:perform_later).with(connected)
    end

    it 'names the commit of a push, and nothing that is none' do
      taking_part do
        Embeddings::SourceChanges.pass_on(RepoReindexJob, repo, after_sha: 'b' * 40)
        Embeddings::SourceChanges.pass_on(RepoReindexJob, repo, after_sha: '--upload-pack=words')
        Embeddings::SourceChanges.pass_on(RepoReindexJob, repo, trigger: 'manual', triggered_by_user_id: admin.id)
      end
      expect(messages.map { |message| [message['inputs'].sole.last, *message['options'].values] })
        .to eq([['b' * 40, 'push', nil], [nil, 'push', nil], [nil, 'manual', admin.id]])
    end

    it 'reads a repository once more for a message that arrives twice, and sends nothing for it' do
      sent = endpoint
      taking_part { Embeddings::SourceChanges.pass_on(ProjectIndexerJob, repo) }
      entry = take(GenerationWork).sole
      work(entry)
      work_off
      before = [CodeSymbol.order(:id).ids, sent.size]
      work(entry)
      work_off
      expect([CodeSymbol.order(:id).ids, sent.size]).to eq(before)
    end

    it 'does nothing for a repository that is gone, or of another organisation' do
      foreign = create(:organisation, code_indexing_enabled: true)
      GenerationWork.grants[foreign.id] = GenerationGrants.new(foreign)
      taking_part { Embeddings::SourceChanges.pass_on(ProjectIndexerJob, repo) }
      entry = take(GenerationWork).sole
      work(JSON.parse(entry.to_json.gsub(org.id, foreign.id)))
      ProjectRepository.find(repo.id).destroy!
      work(entry)
      expect(Lalabase::Indexer::GitCloner).not_to have_received(:new)
      expect(CodeSymbol.count).to eq(0)
    end

    it 'keeps an old job what it was: it reads, and nothing is sent for what it found' do
      sent = endpoint
      jobs = [ProjectIndexerJob.new(repo), RepoReindexJob.new(repo, after_sha: 'b' * 40)]
      allow(github).to receive(:changed_files).and_return([{ filename: 'app/search.rb', status: 'modified' }])
      jobs.each do |job|
        work(JSON.parse(job.serialize.to_json))
        source('app/search.rb', 'find_all')
      end
      expect(symbols).to eq(%w[send_mail keep_mail find_all])
      expect(state).to eq(['ready', 'b' * 40])
      expect([sent, queued(GenerationWork), stored(current, type: 'CodeSymbol'), ContentEmbedding.count]).to eq([[], [], {}, 0])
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
        ProjectIndex.where(project_repository_id: repo.id, last_indexed_commit: 'a' * 40).update_all(last_indexed_commit: 'c' * 40)
        method.call(*args)
      end
      commit.replace('d' * 40)
      push('b' * 40, { filename: 'app/search.rb', status: 'modified' })
      expect(ProjectIndexRun.order(:created_at).pluck(:trigger, :incremental, :commit_sha)).to eq([['initial', false, 'a' * 40], ['push', false, 'd' * 40]])
      expect(symbols).to eq(%w[send_mail keep_mail of_late_push])
      expect(state.last).to eq('d' * 40)
      expect_covered
    end

    # The revert has the files of the commit the index stood at when it was asked.
    { 'the host' => { after_sha: 'c' * 40 }, 'a person' => { trigger: 'manual' } }.each do |name, arguments|
      it "reads everything again when a push came in between, for a revert that #{name} tells of" do
        asked = Queue.new
        release = Queue.new
        allow(github).to receive(:latest_commit_sha).and_return('c' * 40)
        allow(github).to receive(:changed_files) do |head:, **|
          next [{ filename: 'app/search.rb', status: 'modified' }] unless head == 'c' * 40

          asked << true
          release.pop
          []
        end
        by = Embeddings::Lifecycle::Participant.new(authority:, jobs: GenerationWork)
        record = ProjectRepository.find(repo.id)
        revert, pid = in_thread(:revert, tenant: org) { Embeddings::SourceChanges.with(by) { RepoReindexJob.new.perform(record, **arguments) } }
        Timeout.timeout(20) { asked.pop }
        source('app/search.rb', 'find_all')
        next_operation
        taking_part { RepoReindexJob.new.perform(ProjectRepository.find(repo.id), after_sha: 'b' * 40) }
        expect([state, symbols.last]).to eq([['ready', 'b' * 40], 'find_all'])
        source('app/search.rb', 'find')
        commit.replace('c' * 40)
        release << true
        values_of(revert)
        next_operation
        work_off
        expect([state, symbols.last]).to eq([['ready', 'c' * 40], 'find'])
        expect_covered
      ensure
        stop([revert], [pid], release)
      end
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
        by = Embeddings::Lifecycle::Participant.new(authority:, jobs: GenerationWork)
        record = ProjectRepository.find(repo.id)
        in_thread(name) { Embeddings::SourceChanges.with(by) { ProjectIndexerJob.new.perform(record) } }.tap do
          Timeout.timeout(20) { ready.pop } if name == :first
        end
      end
      expect(waiting_statement(runs.last.last)).to include('project_indexes')
      release << true
      values_of(*runs.map(&:first))
      work_off
      expect(state).to eq(['ready', 'c' * 40])
      expect(symbols).to eq(%w[send_mail keep_mail of_second])
      expect_covered
    ensure
      stop(runs.to_a.map(&:first), runs.to_a.map(&:last), release)
    end
  end
end
