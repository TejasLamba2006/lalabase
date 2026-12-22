# frozen_string_literal: true

module Lalabase
  module Indexer
    # Embeds a batch of extracted symbol hashes and inserts them as CodeSymbol
    # rows for one repository. Shared by the initial index (ProjectIndexerJob —
    # full per-repo replace) and the incremental re-index (RepoReindexJob —
    # per-file replace). insert_all → no per-row ActiveRecord callbacks.
    module SymbolPersistence
      # Raised when the embedding provider returns a different number of vectors
      # than symbols we asked it to embed — see the guard in .persist for why we
      # refuse to insert in that case.
      class EmbeddingCountMismatch < StandardError; end

      # Rows per statement, where no request has to carry their texts.
      SWAP_SLICE = 1000

      # What the extractor says about a symbol. Two that agree in all of it are the same.
      EXTRACTED = %i[symbol_type name qualified_name file_path start_line end_line signature language metadata].freeze

      module_function

      # @param repo [ProjectRepository]
      # @param embed_provider [Lalabase::Llm::Provider] the repository owner’s configured writer
      # @param symbols [Array<Hash>] extractor output (signature, qualified_name, …)
      # @return [Integer] number of rows inserted
      def persist(repo:, embed_provider:, symbols:)
        return 0 if symbols.empty?

        embed_provider.verify_indexing_access!(repo.organisation)
        embeddings = embed_provider.embed_batch(texts: symbols.map { |s| s[:signature] })
        # One embedding per symbol is the contract. If the provider returns fewer
        # (partial response / bug), `zip` would pad rows with a nil embedding and
        # insert_all would SILENTLY persist unsearchable symbols. Fail loudly so
        # the job's rescue marks the index `failed` (and can retry) instead.
        raise EmbeddingCountMismatch, "#{symbols.size} symbols, #{embeddings.size} embeddings" if embeddings.size != symbols.size

        # Provenance stamped once for the whole batch: the full triple on the sidecar
        # rows (embedding v2 PR 2). The CodeSymbol rows carry no provenance since
        # PR 7 — the sidecar row IS the vector-space statement.
        triple = Lalabase::Indexer::EmbeddingColumns.from(embed_provider)

        # Pre-generate the CodeSymbol UUIDs client-side so each sidecar row can point
        # at its symbol deterministically — no reliance on insert_all RETURNING order
        # (embedding v2 PR 2, §3.4b).
        rows = rows_for(repo, symbols)
        # Sidecar rows, one per symbol, keyed to the pre-generated UUID; source_hash
        # over the EXACT signature that was embedded (== row[:signature]). The vector
        # comes from `embeddings`, which is index-aligned with `rows` (both derive
        # from `symbols` in order, and the count guard above proved the sizes match).
        sidecar_rows = rows.each_with_index.map do |row, i|
          {
            organisation_id: row[:organisation_id],
            embeddable_type: 'CodeSymbol', embeddable_id: row[:id],
            **triple,
            embedding: embeddings[i],
            source_hash: ContentEmbedding.source_hash_for(row[:signature]),
            indexed: true, embedded_at: Time.current
          }
        end
        # insert_all: DELIBERATE bulk insert (performance with many symbols); the data
        # comes from the extractor, so model validation is intentionally bypassed here.
        # Both inserts share ONE transaction (m1): joins the caller's
        # CodeSymbol.transaction (ProjectIndexerJob / RepoReindexJob) when present, and
        # is self-sufficient for any future caller without one. Timestamps are filled by
        # insert_all automatically on both tables.
        # insert_all applies the tenant scope over the supplied organisation_id.
        # Both rows must stay with the owner even under a different ambient tenant.
        ActsAsTenant.with_tenant(repo.organisation) do
          CodeSymbol.transaction do
            CodeSymbol.insert_all(rows)
            ContentEmbedding.insert_all(sidecar_rows)
          end
        end
        rows.size
      end

      # The rows alone, in one transaction with the state of the index that vouches
      # for them. For a run beside which somebody else writes the vectors
      # (Embeddings::SourceChanges): the files were read before, nothing in here
      # leaves the process, and two runs of one repository take turns. A symbol that
      # is still the same keeps its row, and with it the vector: reading a repository
      # again asks nobody for what is there. It asks for what is still missing.
      #
      # @param file_paths [Array<String>, nil] replace these files alone, which are
      #   the difference to the commit `base`
      # @return [Boolean] false when another run has moved the index on from `base`
      def swap(index:, symbols:, state:, file_paths: nil, base: nil)
        ActsAsTenant.with_tenant(index.organisation) do
          CodeSymbol.transaction do
            Embeddings::SourceChanges.join(index.organisation_id)
            index.lock!
            next false if file_paths && index.last_indexed_commit != base

            old = CodeSymbol.where(project_repository_id: index.project_repository_id)
            old = old.where(file_path: file_paths) if file_paths
            kept, gone, added = difference(old, rows_for(index.project_repository, symbols))
            gone.each_slice(SWAP_SLICE) { |ids| CodeSymbol.where(id: ids).delete_all }
            added.each_slice(SWAP_SLICE) { |rows| CodeSymbol.insert_all(rows) }
            Embeddings::SourceChanges.look_again(CodeSymbol, kept, index.organisation_id)
            index.update!(state)
          end
        end
      end

      # The ids that stay, the ids that go and the rows that come. The same symbol can
      # stand in a file twice.
      def difference(old, rows)
        stock = old.pluck(:id, *EXTRACTED).group_by { |_, *values| values }.transform_values { |same| same.map(&:first) }
        kept, added = rows.map { |row| stock[row.values_at(*EXTRACTED).map(&:as_json)]&.shift || row }.partition { |found| found.is_a?(String) }
        [kept, stock.values.flatten, added]
      end

      def rows_for(repo, symbols)
        symbols.map do |sym|
          {
            id: SecureRandom.uuid,
            organisation_id: repo.organisation_id,
            project_repository_id: repo.id,
            **EXTRACTED.index_with { |attribute| sym[attribute] },
            metadata: sym[:metadata] || {}
          }
        end
      end
    end
  end
end
