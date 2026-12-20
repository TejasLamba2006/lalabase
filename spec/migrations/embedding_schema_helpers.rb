# frozen_string_literal: true

# Raw writes exercise PostgreSQL even with no model or callbacks for these tables.
module EmbeddingSchemaHelpers
  def db
    ActiveRecord::Base.connection
  end

  def insert_row(table, **attributes)
    columns = attributes.keys.map { |key| db.quote_column_name(key) }.join(', ')
    values = attributes.values.map { |value| db.quote(value.is_a?(Hash) ? value.to_json : value) }.join(', ')
    sql = "INSERT INTO #{db.quote_table_name(table)} (#{columns}) VALUES (#{values})"
    return db.execute(sql) if table.to_sym == :embedding_vectors

    db.select_value("#{sql} RETURNING id")
  end

  def recipient
    { version: 1, kind: 'own', credential_id: nil, account_id: SecureRandom.uuid,
      endpoint: Digest::SHA256.hexdigest('https://api.example.com/v1'),
      provider_organization_id: nil, region: nil, project_id: nil, location: nil }
  end

  def generation(org, **attributes)
    insert_row(:embedding_generations, organisation_id: org.id, embedding_provider: 'openai',
                                       embedding_model: 'test-vector', embedding_dims: 768,
                                       recipient: recipient, request_profile: 'v1:dimensions',
                                       created_at: Time.current, **attributes)
  end

  def rejects(error = ActiveRecord::StatementInvalid, &block)
    expect { db.transaction(requires_new: true, &block) }.to raise_error(error) do |exception|
      expect(exception.cause).to be_a(PG::CheckViolation) if error == ActiveRecord::StatementInvalid
    end
  end
end
