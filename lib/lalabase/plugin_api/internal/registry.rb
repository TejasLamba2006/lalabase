# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # The plugins of this process, the rejected ones too. The code of the core reads them here
      # and not through PluginApi, whose methods are the contract.
      #
      # `lib/` is autoloaded: a code reload replaces this module with an empty registry, and the
      # plugins register again in `config.to_prepare`.
      module Registry
        # What a check or a report can raise by mistake. The last three are no StandardError.
        # Whatever else there is has to end the process: no memory left, a signal, an exit.
        UNEXPECTED = [::StandardError, ::ScriptError, ::SystemStackError, ::SecurityError].freeze

        @entries = {}.freeze
        @locale_files = LocaleFiles.new
        @mutex = ::Mutex.new

        class << self
          # The block finds the package of an identifier, or nil. Raises nothing that UNEXPECTED
          # names.
          def register(id, manifest, &)
            entry, error, repeated = @mutex.synchronize { settle(id, manifest, &) }
            Report.call(entry, error) unless repeated
            entry.registration
          end

          # Sorted by identifier.
          def entries = @entries.values.sort_by(&:id)

          def accepted = entries.select(&:accepted?)

          def entry(id) = @entries[id]

          # Puts back what `entries` returned before. For specs only.
          def restore(entries)
            @mutex.synchronize { @entries = entries.index_by(&:id).freeze }
          end

          private

          # Returns the entry, the error behind a rejection, and whether this was a repetition.
          def settle(given_id, given_manifest)
            id = PlainCopy.call(given_id)
            # Before anything else can end by mistake: what is known stays, whatever comes now.
            known = @entries[id]
            manifest = PlainCopy.call(given_manifest)
            package = yield(id)
            return [known, nil, true] if known&.same_data?(manifest, package)
            raise Rejection.new(:registered_differently, "#{id} is already registered with other data, that registration stays") if known

            warnings = Inspection.new(id:, manifest:, package:, locale_files: @locale_files).call
            [keep(Entry.new(id:, manifest:, package:, warnings:))]
          rescue *UNEXPECTED => e
            [reject(e, known, id:, manifest:, package:), e]
          end

          def reject(error, known, **data)
            unexpected = !error.is_a?(Rejection)
            reason = unexpected ? "a check ended with an unexpected #{error.class}" : error.message
            entry = Entry.new(**data, registration: Registration.new(reason), code: unexpected ? :unexpected_error : error.code)
            known.nil? && Names.id?(entry.id) ? keep(entry) : entry
          end

          def keep(entry)
            @entries = @entries.merge(entry.id => entry).freeze
            entry
          end
        end
      end
    end
  end
end
