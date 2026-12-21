# frozen_string_literal: true

require 'rails_helper'
require_relative 'support'

RSpec.describe Embeddings::Lifecycle, :ci_guard, :real_transactions, :chat_wire do
  include_context 'generation lifecycle'

  let(:project) { create(:project, organisation: org) }
  let(:source) { create(:project_capability, project:) }

  def vector(order, item, hash: ContentEmbedding.source_hash_for(item.description))
    insert_row(:embedding_vectors, organisation_id: org.id, generation_id: order.target_generation_id,
                                   embeddable_type: 'ProjectCapability', embeddable_id: item.id, source_hash: hash,
                                   embedded_at: Time.current, embedding_dims: 1536, embedding: Array.new(1536, 0.1).to_json)
  end

  def current_ids
    db.select_values('SELECT id FROM embedding_transitions WHERE state = \'completed\' AND superseded_by_id IS NULL')
  end

  it 'requires current proof for both steps, including an empty target' do
    order = start(approve)
    [true, { confirmed: true }, Embeddings::Preflight.call(organisation_id: org.id)].each do |report|
      authority.inventory_record = report
      expect_refusal(:unverified) { step(:ready, order) }
    end
    attest_inventory(order.with(attempt: 9), :ready)
    expect_refusal(:unverified) { step(:ready, order) }
    verified = ready(order)
    expect_refusal(:unverified) { step(:complete, verified) }
    expect(current_ids).to be_empty
    expect(complete(verified).state).to eq('completed')
    expect(current_ids).to eq([order.id])
  end

  it 'compares identities and current hashes in both directions even at equal counts' do
    order = start(approve)
    source
    old = create(:project_capability, project:)
    vector(order, old)
    old.delete
    expect_refusal(:incomplete) { ready(order, sources: [source]) }
    db.execute('DELETE FROM embedding_vectors')
    vector(order, source, hash: ContentEmbedding.source_hash_for('previous'))
    expect_refusal(:incomplete) { ready(order, sources: [source]) }
    db.execute('DELETE FROM embedding_vectors')
    vector(order, source)
    verified = ready(order, sources: [source])
    expect(lifecycle.resolve.writer.generation_id).to eq(order.target_generation_id)
    expect(lifecycle.resolve.reader.reason).to eq(:local)
    attest_inventory(verified, :complete, [source])
    source.update!(description: 'changed')
    expect_refusal(:drift) { step(:complete, verified) }
    expect_refusal(:incomplete) { complete(verified, sources: [source]) }
    expect(current_ids).to be_empty
    db.execute('DELETE FROM embedding_vectors')
    vector(order, source)
    expect(complete(verified, sources: [source]).state).to eq('completed')
  end

  it 'does not accept an empty inventory over a missing parent input or an unverified repository' do
    order = start(approve)
    source.update_column(:description, '')
    expect_refusal(:unverified) { ready(order) }
    source.delete
    create(:project_repository, organisation: org, project:)
    expect_refusal(:unverified) { ready(order) }
    expect(current_ids).to be_empty
  end

  it 'never counts a vector for a different generation of the same triple' do
    first = start(approve)
    vector(first, source)
    complete(ready(first, sources: [source]), sources: [source])
    authority.operator_id = operator.id
    second = start(approve(kind: 'operator', actor: operator), actor: operator)
    expect(second.target_generation_id).not_to eq(first.target_generation_id)
    expect_refusal(:incomplete) { ready(second, actor: operator, sources: [source]) }
    vector(second, source)
    complete(ready(second, actor: operator, sources: [source]), actor: operator, sources: [source])
    expect(current_ids).to eq([second.id])
    expect(db.select_value('SELECT count(*) FROM embedding_vectors')).to eq(2)
  end

  it 'rolls back the predecessor change on failure before completion and on a deferred check at commit' do
    a = activate
    order = ready(start(approve(kind: 'selection', package_id: publish('second').id)))
    %w[immediate deferred].each do |timing|
      prefix = timing == 'deferred' ? 'CONSTRAINT ' : ''
      suffix = timing == 'deferred' ? ' DEFERRABLE INITIALLY DEFERRED' : ''
      db.execute(<<~SQL)
        CREATE OR REPLACE FUNCTION pg_temp.reject_completion() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF OLD.state = 'ready' AND NEW.state = 'completed' AND EXISTS (
            SELECT FROM embedding_transitions WHERE id = NEW.from_activation_id AND superseded_by_id = NEW.id
          ) THEN RAISE EXCEPTION 'fixture' USING ERRCODE = '23514'; END IF;
          RETURN NEW;
        END $$;
        CREATE #{prefix}TRIGGER reject_completion AFTER UPDATE ON embedding_transitions#{suffix}
          FOR EACH ROW EXECUTE FUNCTION pg_temp.reject_completion();
      SQL
      expect_refusal(:conflict) { complete(order) }
      expect(current_ids).to eq([a.id])
      expect(lifecycle.resolve.order).to eq(order)
    ensure
      db.execute('DROP TRIGGER IF EXISTS reject_completion ON embedding_transitions')
      db.execute('DROP FUNCTION IF EXISTS pg_temp.reject_completion()')
    end
    expect(complete(order).state).to eq('completed')
    expect(current_ids).to eq([order.id])
  end

  it 'returns past two activations only with a new approval and the exact former generation' do
    a = activate
    previous = lifecycle.resolve.reader
    b = activate(kind: 'selection', package_id: publish('second').id)
    authority.operator_id = operator.id
    c = activate(kind: 'operator', actor: operator, package_id: publish('third').id)
    expect_refusal(:invalid_restore) { preview(**returning(a, restore_generation_id: b.target_generation_id)) }
    expect_refusal(:invalid_restore) { preview(**returning(a, restore_activation_id: c.id)) }
    foreign = create(:organisation)
    other = generation(foreign)
    expect_refusal(:invalid_restore) { preview(**returning(a, restore_generation_id: other)) }
    authority.accounts.delete(package.id)
    expect_refusal(:unknown) { preview(**returning(a)) }
    authority.attest(package, credential.access_token, account:)
    source
    back = start(approve(**returning(a)))
    restoring = lifecycle.resolve
    expect(restoring.writer.reason).to eq(:activation_only)
    expect(restoring.build.reason).to eq(:activation_only)
    expect(restoring.action).to eq(:ready)
    expect_refusal(:invalid_reservation) { step(:reserve, back, units: 0) }
    expect_refusal(:incomplete) { ready(back, sources: [source]) }
    expect(current_ids).to eq([c.id])
    step(:abort, back, reason: 'source')
    delta = start(approve(**returning(a, scope: 'delta')))
    vector(delta, source)
    restored = complete(ready(delta, sources: [source]), sources: [source])
    expect(restored.id).not_to eq(a.id)
    expect(restored.target_generation_id).to eq(a.target_generation_id)
    expect(current_ids).to eq([restored.id])
    expect(lifecycle.current?(previous)).to be(false)
    db.execute('DELETE FROM embedding_vectors')
    package.update_column(:embedding_model, 'proposed')
    expect(lifecycle.resolve).to have_attributes(activation_id: restored.id, action: :review, order: nil)
    expect_refusal(:stale) { complete(delta) }
    expect(wire.calls).to be_empty
  end
end
