# frozen_string_literal: true

require 'rails_helper'
require_relative 'embedding_schema_helpers'

RSpec.describe 'Embedding generation identities', :ci_guard do
  include EmbeddingSchemaHelpers

  let!(:org) { create(:organisation, :ai_disabled) }

  it 'keeps one non-secret account binding across rotation and distinguishes a new account at the same endpoint' do
    credential = create(:ai_credential)
    address = recipient.merge(kind: 'system', credential_id: credential.id)
    first = generation(org, recipient: address)
    credential.update!(access_token: SecureRandom.hex(32))
    stored = db.select_value("SELECT recipient::text FROM embedding_generations WHERE id = '#{first}'")
    expect(JSON.parse(stored)).to eq(address.stringify_keys)
    second = generation(org, recipient: address.merge(account_id: SecureRandom.uuid))
    expect(second).not_to eq(first)
    expect(db.select_value('SELECT count(DISTINCT recipient) FROM embedding_generations')).to eq(2)
  end

  it 'rejects direct rewrites, including replacement of the account and the entire stamp' do
    id = generation(org)
    rejects { db.execute("UPDATE embedding_generations SET recipient = '#{recipient.to_json}' WHERE id = '#{id}'") }
    rejects { db.execute("UPDATE embedding_generations SET embedding_model = 'changed'") }
    rejects { db.execute('DELETE FROM embedding_generations') }
  end

  it 'distinguishes known absence from missing fields and rejects ambiguous bindings or extra secrets' do
    address = recipient
    [address.except(:region), address.merge(account_id: nil), address.merge(credential_id: SecureRandom.uuid),
     address.merge(kind: 'system'), address.merge(version: 2), address.merge(endpoint: 'https://example.org?x=y'),
     address.merge(access_token: 'unexpected'), address.merge(location: { nested: true })].each do |invalid|
      rejects { generation(org, recipient: invalid) }
    end
    rejects { generation(org, embedding_dims: 512) }
    rejects { generation(org, embedding_model: ' ') }
    rejects { generation(org, request_profile: 'unknown') }
  end

  it 'requires a project and location for Vertex' do
    vertex = { embedding_provider: 'google', request_profile: 'v1:output_dimensionality' }
    address = recipient.merge(kind: 'system', credential_id: SecureRandom.uuid, project_id: 'sample', location: 'europe-west3')
    expect(generation(org, **vertex, recipient: address)).to be_present
    rejects { generation(org, **vertex, recipient: address.merge(kind: 'own', credential_id: nil)) }
    rejects { generation(org, **vertex, recipient: address.merge(provider_organization_id: 'unexpected')) }
    rejects { generation(org, **vertex, recipient: address.merge(project_id: nil)) }
    rejects { generation(org, **vertex, recipient: address.merge(location: nil)) }
    %w[Europe-West3 europe_west3 europe-west].each do |location|
      rejects { generation(org, **vertex, recipient: address.merge(location:)) }
    end
  end

  it 'accepts every supported dimension and each provider with exactly its own request profiles' do
    Organisation::SUPPORTED_DIMS.each { |dims| expect(generation(org, embedding_dims: dims)).to be_present }
    %w[openai openai_compatible].product(%w[v1:native v1:dimensions]).each do |provider, profile|
      expect(generation(org, embedding_provider: provider, request_profile: profile)).to be_present
    end
    vertex_address = recipient.merge(kind: 'system', credential_id: SecureRandom.uuid, project_id: 'sample',
                                     location: 'europe-west3')
    rejects { generation(org, embedding_provider: 'google', request_profile: 'v1:dimensions', recipient: vertex_address) }
    rejects { generation(org, request_profile: 'v1:output_dimensionality') }
    rejects { generation(org, embedding_provider: 'mistral') }
  end

  it 'takes an optional provider organisation and region as plain names and the endpoint only as a SHA-256' do
    address = recipient.merge(provider_organization_id: 'org-sample', region: 'eu')
    expect(generation(org, recipient: address)).to be_present
    rejects { generation(org, recipient: address.merge(region: 'eu west')) }
    rejects { generation(org, recipient: address.merge(provider_organization_id: 7)) }
    ['a' * 63, 'A' * 64, 'g' * 64].each do |endpoint|
      rejects { generation(org, recipient: recipient.merge(endpoint:)) }
    end
  end
end
