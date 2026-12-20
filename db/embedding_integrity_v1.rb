# frozen_string_literal: true

# Shared by the migration and schema.rb. Keep this version frozen when adding a
# later migration. All triggers belong to the three new tables.
module EmbeddingIntegrityV1
  def self.install(connection)
    # Resolve tenant and history checks against the tables in this schema.
    schema = connection.quote_table_name(connection.current_schema)
    connection.execute <<~SQL
      CREATE OR REPLACE FUNCTION embedding_preserve_history() RETURNS trigger
      LANGUAGE plpgsql SET search_path = #{schema}, pg_temp AS $$
      BEGIN
        -- Only deletion of the organisation itself may remove the audit trail.
        IF TG_OP = 'DELETE' AND NOT EXISTS (SELECT FROM organisations WHERE id = OLD.organisation_id) THEN
          RETURN OLD;
        END IF;
        RAISE EXCEPTION 'Immutable embedding history' USING ERRCODE = '23514';
      END $$;

      CREATE OR REPLACE TRIGGER embedding_generation_history BEFORE UPDATE OR DELETE ON embedding_generations
        FOR EACH ROW EXECUTE FUNCTION embedding_preserve_history();
      CREATE OR REPLACE TRIGGER embedding_transition_history BEFORE DELETE ON embedding_transitions
        FOR EACH ROW EXECUTE FUNCTION embedding_preserve_history();

      -- A polymorphic source cannot have one FK. Check the tenant-qualified
      -- source under a row lock, including on upserts and direct SQL writes.
      CREATE OR REPLACE FUNCTION embedding_check_source() RETURNS trigger
      LANGUAGE plpgsql SET search_path = #{schema}, pg_temp AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND (OLD.organisation_id, OLD.generation_id, OLD.embeddable_type, OLD.embeddable_id)
          IS DISTINCT FROM (NEW.organisation_id, NEW.generation_id, NEW.embeddable_type, NEW.embeddable_id) THEN
          RAISE EXCEPTION 'Cannot reassign an embedding vector' USING ERRCODE = '23503';
        END IF;
        CASE NEW.embeddable_type
          WHEN 'Fragment' THEN
            PERFORM FROM fragments WHERE id = NEW.embeddable_id AND organisation_id = NEW.organisation_id FOR SHARE;
          WHEN 'CodeSymbol' THEN
            PERFORM FROM code_symbols WHERE id = NEW.embeddable_id AND organisation_id = NEW.organisation_id FOR SHARE;
          WHEN 'ProjectCapability' THEN
            PERFORM FROM project_capabilities WHERE id = NEW.embeddable_id AND organisation_id = NEW.organisation_id FOR SHARE;
          WHEN 'ProjectLayer4Vision' THEN
            PERFORM FROM project_layer4_visions WHERE id = NEW.embeddable_id AND organisation_id = NEW.organisation_id FOR SHARE;
          ELSE RAISE EXCEPTION 'Unsupported embedding source' USING ERRCODE = '23514';
        END CASE;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'Missing embedding source for organisation' USING ERRCODE = '23503';
        END IF;
        RETURN NEW;
      END $$;

      CREATE OR REPLACE TRIGGER embedding_vector_source BEFORE INSERT OR UPDATE ON embedding_vectors
        FOR EACH ROW EXECUTE FUNCTION embedding_check_source();

      CREATE OR REPLACE FUNCTION embedding_check_transition() RETURNS trigger
      LANGUAGE plpgsql SET search_path = #{schema}, pg_temp AS $$
      DECLARE
        mutable CONSTANT text[] := ARRAY['state', 'attempt', 'reason', 'finished_at', 'reserved_units', 'inflight_batch'];
        current_id uuid;
      BEGIN
        IF TG_OP = 'INSERT' THEN
          SELECT id INTO current_id FROM embedding_transitions
            WHERE organisation_id = NEW.organisation_id AND state = 'completed' AND superseded_by_id IS NULL;
          IF NEW.state <> 'approved' OR NEW.attempt <> 0 OR NEW.reserved_units <> 0
            OR NEW.from_activation_id IS DISTINCT FROM current_id THEN
            RAISE EXCEPTION 'Expected approval against the current activation' USING ERRCODE = '23514';
          END IF;
          IF NEW.kind = 'rollback' AND NOT EXISTS (
            SELECT FROM embedding_transitions WHERE organisation_id = NEW.organisation_id
              AND id = NEW.restore_activation_id AND state = 'completed' AND superseded_by_id IS NOT NULL
              AND target_generation_id = NEW.target_generation_id
          ) THEN
            RAISE EXCEPTION 'Invalid rollback target' USING ERRCODE = '23514';
          END IF;
          RETURN NEW;
        END IF;

        -- The old activation is superseded first, freeing the partial unique
        -- index. A deferred constraint below verifies the other half at commit.
        IF OLD.state = 'completed' AND OLD.superseded_by_id IS NULL AND NEW.superseded_by_id IS NOT NULL
          AND to_jsonb(OLD) - 'superseded_by_id' = to_jsonb(NEW) - 'superseded_by_id' THEN
          RETURN NEW;
        END IF;
        -- An interrupted call can settle after cancellation. Keep its charge
        -- and the terminal outcome, clearing only the reconciliation marker.
        IF OLD.state = 'aborted' AND OLD.inflight_batch IS NOT NULL AND NEW.inflight_batch IS NULL
          AND to_jsonb(OLD) - 'inflight_batch' = to_jsonb(NEW) - 'inflight_batch' THEN
          RETURN NEW;
        END IF;
        IF OLD.state IN ('completed', 'aborted') OR to_jsonb(OLD) - mutable <> to_jsonb(NEW) - mutable THEN
          RAISE EXCEPTION 'Immutable embedding approval or outcome' USING ERRCODE = '23514';
        END IF;
        IF NOT (NEW.state = OLD.state OR NEW.state = 'aborted'
          OR (OLD.state IN ('approved', 'paused', 'ready') AND NEW.state = 'building')
          OR (OLD.state = 'building' AND NEW.state IN ('paused', 'ready'))
          OR (OLD.state = 'ready' AND NEW.state = 'completed')) THEN
          RAISE EXCEPTION 'Invalid embedding transition' USING ERRCODE = '23514';
        END IF;
        IF NEW.attempt <> OLD.attempt + (NEW.state = 'building' AND OLD.state <> 'building')::integer THEN
          RAISE EXCEPTION 'Invalid embedding attempt' USING ERRCODE = '23514';
        END IF;
        IF OLD.inflight_batch IS NULL AND NEW.inflight_batch IS NOT NULL THEN
          IF OLD.state <> 'building' OR NEW.state <> 'building'
            OR NEW.reserved_units <> OLD.reserved_units + (NEW.inflight_batch->>'units')::numeric THEN
            RAISE EXCEPTION 'Invalid batch reservation' USING ERRCODE = '23514';
          END IF;
        ELSIF NEW.reserved_units <> OLD.reserved_units OR (OLD.inflight_batch IS NOT NULL AND
          (NEW.inflight_batch IS DISTINCT FROM OLD.inflight_batch AND
           (NEW.inflight_batch IS NOT NULL OR NEW.state <> OLD.state))) THEN
          RAISE EXCEPTION 'Settle the outstanding batch separately' USING ERRCODE = '23514';
        END IF;
        IF NEW.state = 'completed' AND NEW.from_activation_id IS NOT NULL AND NOT EXISTS (
          SELECT FROM embedding_transitions WHERE organisation_id = NEW.organisation_id
            AND id = NEW.from_activation_id AND state = 'completed' AND superseded_by_id = NEW.id
        ) THEN
          RAISE EXCEPTION 'Missing predecessor handoff' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END $$;

      CREATE OR REPLACE TRIGGER embedding_transition_write BEFORE INSERT OR UPDATE ON embedding_transitions
        FOR EACH ROW EXECUTE FUNCTION embedding_check_transition();

      CREATE OR REPLACE FUNCTION embedding_check_successor() RETURNS trigger
      LANGUAGE plpgsql SET search_path = #{schema}, pg_temp AS $$
      BEGIN
        IF EXISTS (SELECT FROM organisations WHERE id = NEW.organisation_id) AND NOT EXISTS (
          SELECT FROM embedding_transitions WHERE organisation_id = NEW.organisation_id
            AND id = NEW.superseded_by_id AND from_activation_id = NEW.id AND state = 'completed'
        ) THEN
          RAISE EXCEPTION 'Incomplete activation handoff' USING ERRCODE = '23514';
        END IF;
        RETURN NULL;
      END $$;

      DROP TRIGGER IF EXISTS embedding_transition_handoff ON embedding_transitions;
      CREATE CONSTRAINT TRIGGER embedding_transition_handoff AFTER UPDATE ON embedding_transitions
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
        WHEN (OLD.superseded_by_id IS NULL AND NEW.superseded_by_id IS NOT NULL)
        EXECUTE FUNCTION embedding_check_successor();
    SQL
  end
end
