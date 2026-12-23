# frozen_string_literal: true

require 'rails_helper'

# The form of a message, at its edges: what is read back as written, and the
# first value past each limit, which drops the whole message.
RSpec.describe Embeddings::Lifecycle::Message, :aggregate_failures do
  let(:org) { SecureRandom.uuid }
  let(:served) { Embeddings::Lifecycle::Place.new(activation_id: SecureRandom.uuid, generation_id: SecureRandom.uuid, order_id: nil, attempt: nil) }
  let(:ordered) { served.with(order_id: SecureRandom.uuid, attempt: 1) }
  let(:checksum) { 'a' * 64 }
  let(:batch) { Embeddings::OrganisationReindexer::BATCH_SIZE }

  def inputs(count, hash = checksum) = Array.new(count) { [SecureRandom.uuid, hash] }

  def content(type: 'CodeSymbol', place: served, role: place ? 'writer' : 'local', count: 1, hash: checksum)
    described_class.new(organisation_id: org, role:, place:, work: 'content', type:, inputs: inputs(count, hash))
  end

  def repository(work: 'index', commit: nil, options: { 'trigger' => 'manual', 'user_id' => nil })
    described_class.new(organisation_id: org, role: 'local', work:, type: 'ProjectRepository', inputs: [[SecureRandom.uuid, commit]], options:)
  end

  def build(place: ordered, **) = described_class.new(organisation_id: org, role: 'build', place:, work: 'build', **)

  # Through the queue: JSON and back.
  def read_back(message) = described_class.parse(JSON.parse(message.payload.to_json))

  def expect_read_back(message) = expect(read_back(message)).to eq(message)

  def expect_dropped(message)
    expect { read_back(message) }.to raise_error(Embeddings::Lifecycle::Refused) { |error| expect(error.reason).to eq(:unknown_message) }
  end

  it 'reads back every kind of work as it was written' do
    expect_read_back(content)
    expect_read_back(content(place: ordered))
    expect_read_back(content(place: ordered.with(activation_id: nil)))
    expect_read_back(content(type: 'Note', place: nil))
    expect_read_back(build)
    expect_read_back(repository)
    expect_read_back(repository(work: 'reindex', commit: 'f' * 40))
  end

  describe 'the number of inputs' do
    it 'takes one record with a text of its own, and no second one' do
      Embeddings::SourceChanges::Tree::OWNERS.each do |type|
        expect_read_back(content(type:, place: nil))
        expect_read_back(content(type:))
        expect_dropped(content(type:, place: nil, count: 2))
        expect_dropped(content(type:, count: 2))
      end
    end

    it 'takes the inputs of the index up to a batch, for a place only' do
      Embeddings::SourceChanges::Tree::INPUTS.each do |type|
        expect_read_back(content(type:, count: batch))
        expect_dropped(content(type:, count: batch + 1))
        expect_dropped(content(type:, place: nil))
      end
    end

    it 'takes no message without an input' do
      expect_dropped(content(count: 0))
      expect_dropped(content(type: 'Note', place: nil, count: 0))
    end
  end

  describe 'the place' do
    it 'names an order with an attempt from one on' do
      expect_read_back(content(place: ordered.with(attempt: 1)))
      [0, -1, nil, '1', 1.0].each { |attempt| expect_dropped(content(place: ordered.with(attempt:))) }
    end

    it 'names what serves with its activation, and without an attempt' do
      expect_dropped(content(place: served.with(activation_id: nil)))
      expect_dropped(content(place: served.with(attempt: 1)))
    end

    it 'takes ids only in their written form' do
      expect_dropped(content(place: served.with(generation_id: 'ABCDEF00-0000-4000-8000-000000000000')))
      expect_dropped(content(place: ordered.with(order_id: 'order')))
    end

    it 'goes with the writer, and no place with the local work' do
      expect_dropped(content(role: 'local'))
      expect_dropped(content(type: 'Note', place: nil, role: 'writer'))
    end
  end

  it 'takes a checksum of exactly 64 small hex digits' do
    expect_read_back(content(hash: '0' * 64))
    ['a' * 63, 'a' * 65, 'A' * 64, "#{'a' * 63}g"].each { |hash| expect_dropped(content(hash:)) }
  end

  describe 'a repository' do
    it 'is read for every trigger a run knows, by somebody or nobody' do
      ProjectIndexRun::TRIGGERS.each do |trigger|
        expect_read_back(repository(options: { 'trigger' => trigger, 'user_id' => nil }))
        expect_read_back(repository(options: { 'trigger' => trigger, 'user_id' => SecureRandom.uuid }))
      end
      expect_dropped(repository(options: { 'trigger' => 'webhook', 'user_id' => nil }))
      expect_dropped(repository(options: { 'trigger' => 'manual', 'user_id' => 'admin' }))
      expect_dropped(repository(options: { 'trigger' => 'manual' }))
    end

    it 'is read again at a commit, and read anew without one' do
      ['abcdef0', 'f' * 64].each { |commit| expect_read_back(repository(work: 'reindex', commit:)) }
      ['abcdef', 'f' * 65, 'ABCDEF0'].each { |commit| expect_dropped(repository(work: 'reindex', commit:)) }
      expect_dropped(repository(commit: 'abcdef0'))
    end
  end

  it 'builds for an order and nothing else' do
    expect_dropped(build(place: served))
    expect_dropped(build(place: nil))
    expect_dropped(build(type: 'Note'))
    expect_dropped(build(inputs: inputs(1)))
    expect_dropped(build(options: { 'trigger' => 'manual' }))
  end

  it 'accepts a position in the build only with the ids for that kind of input' do
    id = SecureRandom.uuid
    expect_read_back(build(options: { 'after' => ['CodeSymbol', id] }))
    expect_read_back(build(options: { 'after' => ['Fragment', 'Note', SecureRandom.uuid, id] }))
    expect_dropped(build(options: { 'after' => ['Fragment', id] }))
    expect_dropped(build(options: { 'after' => ['Fragment', 'CodeSymbol', id, id] }))
    expect_dropped(build(options: { 'after' => ['Note', id] }))
    expect_dropped(build(options: { 'after' => ['CodeSymbol', 'a text'] }))
    expect_dropped(build(options: { 'after' => ['CodeSymbol', id, nil] }))
  end

  it 'is of this version, written as a number' do
    payload = JSON.parse(content.payload.to_json)
    expect { described_class.parse(payload.merge('v' => '1')) }.to raise_error(Embeddings::Lifecycle::Refused)
    expect { described_class.parse(payload.except('options')) }.to raise_error(Embeddings::Lifecycle::Refused)
  end
end
