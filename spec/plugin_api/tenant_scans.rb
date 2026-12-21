# frozen_string_literal: true

# Each tenant needs its own policy and aggregate queries. Finish (and raise
# on) each scan at the tenant boundary. Repeated reads within a tenant stay
# in one scan, including all projects and tickets in the volume example.
RSpec.shared_context 'per-tenant query scans' do
  before(:each, :multiple_tenants) do
    previous = nil
    allow(ActsAsTenant).to receive(:with_tenant).and_wrap_original do |original, tenant, &block|
      next original.call(tenant, &block) unless Prosopite.scan?

      if previous && previous != tenant
        Prosopite.finish
        Prosopite.scan
      end
      previous = tenant
      original.call(tenant, &block)
    end
  end
end
