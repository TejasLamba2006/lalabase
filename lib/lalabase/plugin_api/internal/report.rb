# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # Tells the operator what came of a registration: a rejection is one line in the log and
      # one report to Rails.error, a warning is one line. A log or a subscriber that fails does not
      # fail the registration, unless with what has to end the process (Registry::UNEXPECTED).
      module Report
        SOURCE = 'lalabase.plugin_api'

        class << self
          # `error` is the Rejection, or what a check raised by mistake.
          def call(entry, error)
            quietly { lines(entry, error).each { |text| Rails.logger&.warn(Wording.line("[PluginApi] #{Wording.show(entry.id)} #{text}")) } }
            return if entry.accepted?

            quietly do
              Rails.error.report(error, handled: true, severity: :warning, source: SOURCE,
                                        context: { plugin_id: Names.id?(entry.id) ? entry.id : Wording.show(entry.id), code: entry.code })
            end
          end

          private

          def lines(entry, error)
            return entry.warnings.map(&:text) if entry.accepted?

            # Without a subscriber the log is the only place that ever names the mistake.
            cause = " (#{Wording.sentence(error.message.to_s)})" unless error.is_a?(Rejection)
            ["rejected: #{entry.registration.rejection_reason}#{cause}"]
          end

          def quietly
            yield
          rescue *Registry::UNEXPECTED
            # A log or a subscriber that fails is no reason to stop a boot. Rails.error lets
            # through what a subscriber raises that is no StandardError.
          end
        end
      end
    end
  end
end
