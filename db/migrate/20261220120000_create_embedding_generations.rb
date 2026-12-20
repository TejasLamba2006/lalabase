# frozen_string_literal: true

require_relative '../embedding_integrity_v1'

# Independent of the old triple-keyed tables. In particular, two deployments of
# the same model can hold a vector for the same source during a switch.
class CreateEmbeddingGenerations < ActiveRecord::Migration[8.1]
  UUID = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  # Frozen with this migration, not read from Organisation::SUPPORTED_DIMS.
  DIMS = [768, 1024, 1536, 3072].freeze

  def up
    generations
    vectors
    transitions
    EmbeddingIntegrityV1.install(connection)
  end

  def down
    # Roll back the application with the unused tables in place. Even a check
    # for empty tables could race a concurrent first writer.
    raise ActiveRecord::IrreversibleMigration, 'Preserve embedding history'
  end

  private

  def generations
    create_table :embedding_generations, id: :uuid do |t|
      t.references :organisation, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.text :embedding_provider, :embedding_model, :request_profile, null: false
      t.integer :embedding_dims, null: false
      t.jsonb :recipient, null: false
      t.datetime :created_at, null: false
      t.index %i[organisation_id id], unique: true, name: 'embedding_generation_owner'
      t.index %i[organisation_id id embedding_dims], unique: true, name: 'embedding_generation_dimensions'
      t.check_constraint "embedding_model ~ '[^[:space:]]' AND embedding_dims IN (#{DIMS.join(', ')})",
                         name: 'embedding_generation_stamp'
      t.check_constraint <<~SQL.squish, name: 'embedding_generation_profile'
        (embedding_provider IN ('openai', 'openai_compatible') AND request_profile IN ('v1:native', 'v1:dimensions'))
        OR (embedding_provider = 'google' AND request_profile = 'v1:output_dimensionality')
      SQL
      t.check_constraint recipient_check, name: 'embedding_generation_recipient'
    end
  end

  # account_id is an opaque, stable, non-secret account binding, independent of
  # both the rotating key and the credential record. Store only the SHA-256 of
  # the canonical endpoint (including its path), never an arbitrary URL or token.
  def recipient_check
    keys = %w[version kind account_id credential_id endpoint provider_organization_id region project_id location]
    <<~SQL.squish
      (#{closed_object('recipient', keys)}
       AND recipient->'version' = '1'::jsonb
       AND recipient->>'account_id' ~ '#{UUID}'
       AND jsonb_typeof(recipient->'endpoint') = 'string' AND recipient->>'endpoint' ~ '^[0-9a-f]{64}$'
       AND ((recipient->>'kind' = 'own' AND recipient->'credential_id' = 'null'::jsonb)
         OR (recipient->>'kind' = 'system' AND recipient->>'credential_id' ~ '#{UUID}'))
       AND #{optional_name('provider_organization_id')}
       AND #{optional_name('region')}
       AND CASE WHEN embedding_provider = 'google' THEN
             recipient->>'kind' = 'system' AND recipient->'provider_organization_id' = 'null'::jsonb
             AND jsonb_typeof(recipient->'project_id') = 'string' AND recipient->>'project_id' ~ '^[^[:space:]]+$'
             AND recipient->>'location' ~ '^[a-z]+-[a-z]+[0-9]+$'
           ELSE recipient->'project_id' = 'null'::jsonb AND recipient->'location' = 'null'::jsonb END
      ) IS TRUE
    SQL
  end

  def optional_name(key)
    "(recipient->'#{key}' = 'null'::jsonb OR (jsonb_typeof(recipient->'#{key}') = 'string' AND recipient->>'#{key}' ~ '^[^[:space:]]+$'))"
  end

  def closed_object(column, keys)
    list = "ARRAY[#{keys.map { |key| quote(key) }.join(', ')}]::text[]"
    "jsonb_typeof(#{column}) = 'object' AND #{column} ?& #{list} AND (#{column} - #{list}) = '{}'::jsonb"
  end

  # The event timestamps embedded_at, approved_at and finished_at are the only clocks needed.
  def vectors
    create_table :embedding_vectors, primary_key: %i[organisation_id generation_id embeddable_type embeddable_id] do |t| # rubocop:disable Rails/CreateTableWithTimestamps
      t.references :organisation, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.uuid :generation_id, :embeddable_id, null: false
      t.text :embeddable_type, :source_hash, null: false
      t.integer :embedding_dims, null: false
      t.vector :embedding, null: false
      t.datetime :embedded_at, null: false
      t.check_constraint "embeddable_type IN ('Fragment', 'CodeSymbol', 'ProjectCapability', 'ProjectLayer4Vision')",
                         name: 'embedding_vector_source_type'
      t.check_constraint "source_hash ~ '^[0-9a-f]{64}$'", name: 'embedding_vector_source_hash'
      t.check_constraint 'vector_dims(embedding) = embedding_dims', name: 'embedding_vector_dimensions'
      t.index %i[organisation_id embeddable_type embeddable_id], name: 'embedding_vectors_by_source'
    end
    add_foreign_key :embedding_vectors, :embedding_generations,
                    column: %i[organisation_id generation_id embedding_dims],
                    primary_key: %i[organisation_id id embedding_dims]

    # Empty table. Build these in the migration transaction. Only the 3072
    # index needs half precision, the stored vector remains full precision.
    { 'Fragment' => 'l2', 'CodeSymbol' => 'cosine' }.each do |type, metric|
      DIMS.each do |dims|
        cast = dims == 3072 ? 'halfvec' : 'vector'
        add_index :embedding_vectors, "((embedding)::#{cast}(#{dims})) #{cast}_#{metric}_ops",
                  using: :hnsw, name: "embedding_vectors_#{type.underscore}_#{dims}_#{metric}",
                  where: "embeddable_type = '#{type}' AND embedding_dims = #{dims}"
      end
    end
  end

  def transitions
    create_table :embedding_transitions, id: :uuid do |t| # rubocop:disable Rails/CreateTableWithTimestamps
      t.references :organisation, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.uuid :target_generation_id, :approved_by_id, null: false
      t.uuid :from_activation_id, :restore_activation_id, :superseded_by_id
      t.text :kind, :approver_kind, null: false
      t.text :state, null: false, default: 'approved'
      t.text :reason
      t.integer :attempt, null: false, default: 0
      t.jsonb :approval, null: false
      t.datetime :approved_at, null: false
      t.datetime :finished_at
      t.bigint :limit_units, null: false
      t.bigint :reserved_units, null: false, default: 0
      t.jsonb :inflight_batch
      t.index %i[organisation_id id], unique: true, name: 'embedding_transition_owner'
      t.index :organisation_id, unique: true, where: "state IN ('approved', 'building', 'paused', 'ready')",
                                name: 'embedding_transitions_one_open'
      t.index :organisation_id, unique: true, where: "state = 'completed' AND superseded_by_id IS NULL",
                                name: 'embedding_transitions_one_current'
      t.index %i[organisation_id target_generation_id], unique: true, where: "kind <> 'rollback'",
                                                        name: 'embedding_transitions_one_origin'
      # An approval can observe the old state, wait on the open index and
      # resume after completion. A predecessor (including the initial slot)
      # stays claimed through completion, and is released only by an abort.
      t.index "organisation_id, COALESCE(from_activation_id::text, 'initial')", unique: true,
                                                                                where: "state <> 'aborted'",
                                                                                name: 'embedding_transitions_one_successor'
      transition_checks(t)
    end
    add_foreign_key :embedding_transitions, :embedding_generations,
                    column: %i[organisation_id target_generation_id], primary_key: %i[organisation_id id]
    %i[from_activation_id restore_activation_id superseded_by_id].each do |ref|
      add_foreign_key :embedding_transitions, :embedding_transitions,
                      column: [:organisation_id, ref], primary_key: %i[organisation_id id]
    end
  end

  def transition_checks(table)
    table.check_constraint <<~SQL.squish, name: 'embedding_transition_kind'
      kind IN ('initial', 'cutover', 'selection', 'operator', 'rollback')
      AND (kind IN ('initial', 'cutover')) = (from_activation_id IS NULL)
      AND (kind = 'rollback') = (restore_activation_id IS NOT NULL)
      AND id IS DISTINCT FROM from_activation_id AND id IS DISTINCT FROM restore_activation_id
      AND id IS DISTINCT FROM superseded_by_id AND approver_kind IN ('user', 'operator')
    SQL
    table.check_constraint <<~SQL.squish, name: 'embedding_transition_state'
      state IN ('approved', 'building', 'paused', 'ready', 'completed', 'aborted')
      AND (state IN ('completed', 'aborted')) = (finished_at IS NOT NULL)
      AND (state IN ('paused', 'aborted')) = (reason IS NOT NULL)
      AND (reason IS NULL OR reason IN ('operator', 'budget', 'quota', 'access', 'source', 'provider', 'interrupted'))
      AND (superseded_by_id IS NULL OR state = 'completed') AND attempt >= 0
    SQL
    table.check_constraint 'reserved_units BETWEEN 0 AND limit_units', name: 'embedding_transition_limit'
    table.check_constraint <<~SQL.squish, name: 'embedding_transition_approval'
      (#{closed_object('approval', %w[package_id scope unit estimated_units price_basis keep_source])}
       AND (approval->'package_id' = 'null'::jsonb OR approval->>'package_id' ~ '#{UUID}')
       AND approval->>'scope' IN ('full', 'delta', 'activate')
       AND approval->>'unit' IN ('credits', 'micro_eur')
       AND approval->>'price_basis' ~ '#{UUID}'
       AND jsonb_typeof(approval->'keep_source') = 'boolean'
       AND jsonb_typeof(approval->'estimated_units') = 'number'
       AND approval->>'estimated_units' ~ '^[0-9]+$'
       AND (approval->>'estimated_units')::numeric <= limit_units) IS TRUE
    SQL
    table.check_constraint <<~SQL.squish, name: 'embedding_transition_batch'
      inflight_batch IS NULL OR (state IN ('building', 'paused', 'aborted')
       AND #{closed_object('inflight_batch', %w[id attempt units reference])}
       AND inflight_batch->>'id' ~ '#{UUID}' AND inflight_batch->>'reference' ~ '#{UUID}'
       AND inflight_batch->'attempt' = to_jsonb(attempt)
       AND jsonb_typeof(inflight_batch->'units') = 'number'
       AND inflight_batch->>'units' ~ '^[0-9]+$'
       AND (inflight_batch->>'units')::numeric <= reserved_units) IS TRUE
    SQL
  end
end
