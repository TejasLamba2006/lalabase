# frozen_string_literal: true

# Trust boundary for facts the local settings cannot establish.
# Entry point: binding, authorize!, price, inventory, allow_transport!
module Embeddings
  class Lifecycle
    # Implementations are trusted application dependencies, never request data.
    # A binding must independently attest the *live* key and deployment for
    # this tenant and selection. A credential ID alone cannot do that.
    class Authority
      Binding = Data.define(:organisation_id, :package_id, :credential_id, :account_id, :deployment)
      Price = Data.define(:unit, :estimated_units, :limit_units, :price_basis)

      Permission = Data.define(:subject, :action)

      # Called with organisation:, package: and credential: from a fresh read.
      def binding(**)
        nil
      end

      # Check the exact subject and action, including operator authority,
      # model capability and continued permission to use a retained access.
      def authorize!(subject, action:)
        grant = permission(subject, action:)
        raise Refused, :unauthorized unless grant.is_a?(Permission) && grant.subject == subject && grant.action == action
      end

      def permission(_subject, **)
        nil
      end

      # Requires an independently priced scope and an enforceable ceiling.
      # A rate change must invalidate the basis, even for an empty corpus.
      def price(_subject, **)
        raise Refused, :unpriced
      end

      # Expected current source fingerprint under the writer barrier.
      def inventory(_order, **)
        raise Refused, :unverified
      end

      # No live transfers or charging. A separate grant is required even
      # for an isolated, cost-free transport.
      def allow_transport!(route)
        grant = transport_permission(route)
        raise Refused, :transport_disabled unless grant.is_a?(Permission) && grant.subject == route && grant.action == :send
      end

      def transport_permission(_route)
        nil
      end
    end
  end
end
