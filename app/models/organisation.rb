# frozen_string_literal: true

# == Schema Information
#
# Table name: organisations
#
#  id                        :uuid             not null, primary key
#  ai_access_token           :text
#  ai_activated_at           :datetime
#  ai_api_base               :string
#  ai_connection_checked_at  :datetime
#  ai_connection_status      :string
#  ai_enabled                :boolean          default(FALSE), not null
#  ai_package_selected_at    :datetime
#  ai_package_tier_key       :string
#  ai_provider               :string           default("openai")
#  ai_quota_buffer_override  :integer
#  ai_quota_credits_override :integer
#  data_import_enabled       :boolean          default(FALSE), not null
#  domain                    :string
#  email_subject_prefix      :string
#  embedding_access_token    :text
#  embedding_api_base        :string
#  embedding_dims            :integer
#  embedding_model           :string
#  embedding_provider        :string
#  embedding_retention_limit :integer          default(2), not null
#  name                      :string
#  notification_sender_email :string
#  preferred_chat_model      :string
#  project_chat_enabled      :boolean          default(FALSE), not null
#  subdomain                 :string
#  created_at                :datetime         not null
#  updated_at                :datetime         not null
#  account_id                :uuid
#  active_embedding_space_id :uuid
#  ai_activated_by_id        :uuid
#  ai_organization_id        :string
#  ai_package_id             :uuid
#  ai_package_selected_by_id :uuid
#  embedding_organization_id :string
#  meeting_inbox_project_id  :uuid
#
# Indexes
#
#  index_organisations_on_account_id                 (account_id)
#  index_organisations_on_ai_activated_by_id         (ai_activated_by_id)
#  index_organisations_on_ai_package_id              (ai_package_id)
#  index_organisations_on_ai_provider                (ai_provider)
#  index_organisations_on_meeting_inbox_project_id   (meeting_inbox_project_id)
#  index_organisations_on_notification_sender_email  (notification_sender_email)
#
# Foreign Keys
#
#  fk_rails_...  (account_id => accounts.id)
#  fk_rails_...  (active_embedding_space_id => embedding_spaces.id) ON DELETE => nullify
#  fk_rails_...  (ai_activated_by_id => users.id) ON DELETE => nullify
#  fk_rails_...  (ai_package_id => ai_packages.id)
#  fk_rails_...  (ai_package_selected_by_id => users.id) ON DELETE => nullify
#  fk_rails_...  (meeting_inbox_project_id => projects.id) ON DELETE => nullify
#

class Organisation < ApplicationRecord
  # Billing bundling level (plan doc/billing_agentur_konto_plan.md D2/D3).
  # optional: true, because account_id is still nullable (backfill via T4/T3
  # runs outside this migration) -- becomes NOT NULL in a later migration
  # after the backfill.
  belongs_to :account, optional: true

  # ================================
  # AI CREDENTIALS SYSTEM
  # ================================
  # Chat uses the selected package tier or an explicit own configuration.
  # Embedding and speech access are resolved independently.
  # ================================

  # Encrypt AI credentials
  encrypts :ai_access_token, deterministic: false
  # Per-org embedding BYOK token (own sovereign / OpenAI-compatible endpoint).
  # Separate from chat: embeddings route off the embedding_* columns, not ai_*.
  encrypts :embedding_access_token, deterministic: false

  # Maintenance rewrite path for the two encrypted columns above (backfill +
  # key rotation): rake encryption:reencrypt_tokens → .reencrypt_tokens!
  # Registered HERE and not on Admin::Organisation: exactly ONE model per table
  # may register (guard: spec/models/token_reencryptable_guard_spec.rb), and
  # the runtime model is the table's owner — the shadow only mirrors the
  # `encrypts` declarations (shadow symmetry, same guard spec).
  include TokenReencryptable
  reencrypts_tokens :ai_access_token, :embedding_access_token

  # Associations
  has_many :memberships, dependent: :destroy
  # The subdomain it is shown under, and the old names it still holds
  # (doc/org_subdomains_plan.md). The foreign key deletes them with the organisation
  # (ON DELETE CASCADE), also on the admin twin, which declares no association for them.
  has_many :subdomains, class_name: 'OrganisationSubdomain', inverse_of: :organisation, dependent: :delete_all
  has_one :current_subdomain, -> { current }, class_name: 'OrganisationSubdomain',
                                              inverse_of: :organisation, dependent: nil
  has_many :users, through: :memberships
  has_many :invitations, dependent: :destroy
  has_many :roles, dependent: :destroy
  has_many :projects, dependent: :destroy
  # Read it through #meeting_inbox: the column alone does not say whether the
  # project still takes meetings.
  belongs_to :meeting_inbox_project, class_name: 'Project', optional: true, inverse_of: false
  has_many :tickets, through: :projects
  has_many :smart_folders, dependent: :destroy
  # Project#view_configurations takes the rows of a project; this one takes the
  # rows without a project (the base view of "Alle Meetings"). The FK is NO ACTION.
  has_many :view_configurations, dependent: :destroy
  has_many :ai_usages, dependent: :destroy
  has_many :codebase_import_files, dependent: :destroy
  has_many :tags, dependent: :destroy
  # The shared people directory (Person). Rails-driven cleanup like the rows above.
  has_many :people, dependent: :destroy
  has_many :personal_access_token_organisations, dependent: :destroy

  # The one order for lists of organisations a person sees: by name ignoring case, then by id
  # (two organisations may share a name). reorder, so it wins over an order already on the
  # relation. The org switcher, its unread signal, the token inbox overview and the API lists
  # use it, so the terminal shows the order of the app. Spec: organisation_by_name_spec.rb.
  scope :by_name, -> { reorder(Arel.sql('LOWER(organisations.name) ASC'), :id) }

  # The organisations a token reaches with every project
  # (PersonalAccessToken::Reach#organisation_ids_with_every_project), as a condition of the
  # statement: for the reads that cover a whole organisation and belong to no project (the
  # people directory, the conversations). Chained to the relation the caller already has
  # (`user.active_organisations.reached_with_every_project(reach).by_name`), it keeps that
  # relation's conditions and loads no organisation outside the reach; a reach that holds none
  # with every project gives an empty relation. There is no form without a reach: a caller
  # that reads for a person without a token does not chain it.
  # Spec: organisation_reached_with_every_project_spec.rb.
  scope :reached_with_every_project, ->(reach) { where(id: reach.organisation_ids_with_every_project) }

  # Per-org chat personas (PromptPersona, v2 feature). This association matches
  # only rows with organisation_id = this org, so the GLOBAL pool (organisation_id
  # NULL, shared by all orgs) is never touched — it survives an org deletion.
  # dependent: :destroy (not a DB cascade) keeps us consistent with every other
  # org-owned table here; org deletion is Rails-driven, the DB FKs stay NO ACTION.
  # Invariant for v2: per-org personas must stay system: false — a system: true
  # per-org row would trip prevent_system_destroy and block the whole org delete.
  has_many :prompt_personas, dependent: :destroy
  # Per-user chat answer-style levels (ChatStylePreference, v1.5). Rails-driven
  # cleanup on org deletion, matching every other org-owned table — the FK stays
  # NO ACTION (no DB cascade), so removing this line would make an org delete
  # raise InvalidForeignKey rather than silently orphan rows.
  has_many :chat_style_preferences, dependent: :destroy
  # GDPR org-level AI opt-in (audit 2026-07-03): the admin who enabled AI
  # features. Kept as activation history after deactivation; nullified when
  # the user account is deleted (FK on_delete: :nullify).
  belongs_to :ai_activated_by, class_name: 'User', optional: true

  # Every vector space this org holds (embedding v2 PR 6a). dependent: :destroy for
  # consistency with the other org-owned tables; the DB FK additionally cascades, so a
  # callback-free parent delete cannot orphan them either.
  has_many :embedding_spaces, dependent: :destroy
  # The space that SERVES this org's queries — the pointer the staged switch flips
  # (doc/embedding_v2_pr6_retention_plan.md §4.2). Convenience only: the serving
  # resolution in Lalabase::Llm::Factory deliberately does NOT go through this
  # association, because acts_as_tenant's default scope on EmbeddingSpace would make it
  # resolve to nil under a FOREIGN ambient tenant and silently fall back to the
  # configured space — a B1 breakage with a different cause. See
  # Factory#active_space_row.
  belongs_to :active_embedding_space, class_name: 'EmbeddingSpace', optional: true

  # KI-Pakete P2 (plan §6.1, E1-C): the org's curated bundle. NULL behaves like
  # kind 'custom' — the factory resolution branches on the package, never on a
  # second code path, and existing orgs need no data migration.
  # ai_package_selected_at/_by is the switch protocol (§7); the tier is
  # addressed by ai_package_tier_key (fast/thorough — customer switch in P3).
  belongs_to :ai_package, optional: true
  belongs_to :ai_package_selected_by, class_name: 'User', optional: true

  # D8 (see also the Cross-Model Tension note in the plan, D9): fires on
  # every Organisation creation, including factories/rake tasks. Logic +
  # rationale live in the shared concern (also included by Admin::Organisation).
  include AccountAutoAssignable
  # Shared with Admin::Organisation by construction, see the concern's header.
  # ⚠️ Release 2 of the code-index rename (doc/projekt_chat_abbau_plan.md step 4).
  # `project_chat_enabled` is dropped in release 3, and a model that still SELECTs a
  # dropped column answers 500 on every read -- so it stops being selected HERE, one
  # release earlier. Declared on both twins because both write this table.
  self.ignored_columns += %w[project_chat_enabled]

  include CodeIndexingGated

  # T17: rescues this org's AI consumption onto its Account before
  # `has_many :ai_usages, dependent: :destroy` (above) takes it. Also included
  # by Admin::Organisation -- separate callback cycles, same table.
  include AiUsageRollupFlushable

  # The configurable embedding dimensions (doc/embedding_v2_multidim_plan.md §3.5):
  # 768 (nomic), 1024 (mistral-embed/bge-m3), 1536 (OpenAI-small/today) and, since
  # PR 5b, 3072 (text-embedding-3-large, gemini-embedding-001).
  #
  # Each has its own expression-partial HNSW index on the sidecar (migrations
  # 20260719160000 + 20260731120000 + 20260801120000). The first three fit pgvector's
  # 2000-dim ANN-index limit and are indexed as plain `vector`; 3072 exceeds it and is
  # indexed via a `halfvec` CAST instead (stored at full precision, fp16 only inside
  # the index). Which cast belongs to which dim is NOT decided here — that is
  # Embeddings::NearestNeighbors::INDEX_CAST_TYPE, because the query has to spell the
  # very same cast or the planner silently skips the index.
  #
  # 3072 additionally requires pgvector >= 0.7.0 (halfvec). Below that the index
  # cannot be created at all; the boot check in config/initializers/pgvector_halfvec.rb
  # warns when an org is on 3072 anyway.
  #
  # The ONE source: the org validation, the Admin:: mirror and the credential-JSON
  # clamp in Lalabase::Llm::Factory all read this list.
  SUPPORTED_DIMS = [768, 1024, 1536, 3072].freeze

  # Allowed values for embedding_retention_limit (embedding v2 PR 6, series plan
  # fork §11.4). Lower bound 1 = "keep only the active space"; upper bound 5 caps how
  # much cold vector storage a single org can pin (~6 KB per row per space).
  # The ONE source: the org validation and the Admin:: mirror both read this.
  RETENTION_LIMIT_RANGE = (1..5)

  # Validations
  validates :name, presence: true, uniqueness: true
  validate :meeting_inbox_project_usable, if: :meeting_inbox_project_id_changed?

  # Only the operator forms write quota overrides. A blank restores the
  # system default. Zero is an explicit limit and the upper bound is int4.
  MAX_QUOTA_CREDITS = 2_147_483_647
  ADMIN_QUOTA_FIELDS = %i[ai_quota_credits_override ai_quota_buffer_override].freeze
  ADMIN_FEATURE_FLAGS = %i[data_import_enabled code_indexing_enabled assistant_enabled].freeze

  # Only what a save changes is checked: a legacy value clamped by QuotaLedger
  # must not block an unrelated change, whichever form sends it back unchanged.
  ADMIN_QUOTA_FIELDS.each do |key|
    validates key, on: :admin_settings, if: :"will_save_change_to_#{key}?", allow_nil: true,
                   numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_QUOTA_CREDITS }
  end

  validates_each(*ADMIN_FEATURE_FLAGS, on: :admin_settings) do |org, key, _value|
    next unless org.public_send(:"will_save_change_to_#{key}?")

    # Rails casts almost any non-empty string to true. A malformed checkbox
    # must never enable a feature.
    raw = org.read_attribute_before_type_cast(key)
    org.errors.add(key, :invalid) unless %w[0 1 true false].include?(raw.to_s)
  end

  # S1 honest facade: the org chat provider must be one the Factory can actually
  # build. Lazy `in:` (evaluated per validation) reads AiCredential.implemented_providers
  # so this allow-list can never drift from the Factory registry. Conditional
  # (only when ai_provider is set/changed) so an org carrying a legacy value —
  # e.g. 'google' before the GoogleVertexProvider slice, or the removed 'cohere' —
  # is not invalidated on unrelated saves (mirrors AiCredentialProviderRules).
  # ai_provider is written only org-side (Organisations::AiSettingsController),
  # so unlike AiCredential no Admin:: twin needs the rule.
  before_validation :normalize_ai_provider, if: :will_save_change_to_ai_provider?
  validates :ai_provider, inclusion: {
    in: ->(_org) { AiCredential.implemented_providers },
    message: :supported_provider
  }, allow_blank: true, if: -> { new_record? || will_save_change_to_ai_provider? }
  # v1 embedding lane (1536 dims): only embedding-capable implemented providers.
  # Lazy `in:` derives from the Factory registry + the provider classes'
  # supports_embeddings? declarations (google joined with the Vertex slice) —
  # no hardcoded twin list that could drift.
  validates :embedding_provider, inclusion: {
    in: ->(_org) { AiCredential.embedding_capable_providers },
    message: :supported_provider
  }, allow_blank: true
  # A compatible own access needs both its endpoint and its model. Saving
  # a provider without a key is permitted but does not enable search.
  validates :embedding_api_base, :embedding_model, presence: true,
                                                   if: lambda {
                                                     embedding_provider == AiCredential::PROVIDER_OPENAI_COMPATIBLE &&
                                                       embedding_access_token.present?
                                                   }
  # Embedding dimension (doc/embedding_v2_multidim_plan.md §3.2): first-class part
  # of the vector-space triple. Accepts nil (→ system default 1536) or any
  # SUPPORTED_DIMS value; allow_nil keeps an unconfigured org byte-identical to
  # today's behaviour. Mirrored in Admin::Organisation (same table, admin writes
  # bypass this model) — deliberate duplication, keep both in sync.
  #
  # CHANGING this on an existing org is a vector-space switch WITHOUT a net until
  # PR 6: retrieval resolves the new triple immediately and returns 0 hits org-wide
  # until the reindex is through. The procedure is documented in the self-hosting
  # BYOK docs (03-configuration/02-ai-byok) — there is no UI for this on purpose.
  validates :embedding_dims, inclusion: {
    in: SUPPORTED_DIMS,
    message: :supported_dimension
  }, allow_nil: true

  # How many vector spaces this org keeps (embedding v2 PR 6, series plan §6.2 /
  # fork §11.4): the active one plus N−1 retained older ones. A SETTING, not a system
  # constant — an org deliberately evaluating three models should be able to say so
  # without a deploy ([[feedback_configurable_over_hardcoded]]).
  #
  # The GC that reads this ships with PR 6b; the column exists from 6a so
  # `organisations` needs only ONE migration. Its protection rules are policy and live
  # in the GC, not here: the active space and a space under construction are never
  # collected, not even at limit = 1.
  #
  # Mirrored in Admin::Organisation (same table, admin writes bypass this model) —
  # deliberate duplication, keep both in sync.
  validates :embedding_retention_limit, inclusion: {
    in: RETENTION_LIMIT_RANGE,
    message: :supported_retention_limit
  }

  # Added scope
  def active_memberships
    memberships.active
  end

  def active_users
    users.merge(Membership.active)
  end

  # Find or create the default role
  def find_or_create_default_role
    default_role = roles.default_roles.first

    default_role ||= roles.create!(
      title: I18n.t('models.organisation.default_role.title'),
      description: I18n.t('models.organisation.default_role.description'),
      is_default: true
    )

    default_role
  end

  # Find or create the account-admin role
  def find_or_create_account_admin_role
    admin_role = roles.find_by(title: 'account_admin')

    admin_role ||= roles.create!(
      title: 'account_admin',
      description: I18n.t('models.organisation.account_admin_role.description'),
      is_default: false
    )

    admin_role
  end

  # ================================
  # AI Credentials & Client Methods
  # ================================

  # NOTE: (S2): Organisation#ai_client / #ai_client_with_usage_tracking were removed.
  # Every LLM call now routes through the SINGLE gated seam Lalabase::Llm::Factory
  # (chat via .for_chat, embeddings via .for_embeddings), and usage is recorded by
  # Lalabase::Llm::UsageTracking. The GDPR opt-in gate + BYOK routing live there, so
  # there is no longer a second client path to keep in sync.

  include OwnChatAccess

  # The project meetings without a project land in, or nil. An archived project
  # takes no meetings, so it counts as not set; the column stays, restoring the
  # project brings the inbox back. Sets its own tenant: Project requires one, and
  # a token request reads this before it has entered the project.
  def meeting_inbox
    project = ActsAsTenant.with_tenant(self) { meeting_inbox_project }
    project unless project.nil? || project.archived?
  end

  # Check if organisation has its own embedding credentials configured. Mirrors
  # has_own_ai_credentials? but on the independent embedding_* BYOK columns, so an
  # org can run its own sovereign embedding endpoint without touching chat.
  #
  # @param provider [String] embedding provider to check (openai / openai_compatible)
  # @return [Boolean]
  def has_own_embedding_credentials?(provider = embedding_provider)
    embedding_provider.present? && embedding_provider == provider && embedding_access_token.present?
  end

  # Configuration only. The feature gate also checks the opt-in.
  def has_valid_ai_configuration?(provider = AiCredential::PROVIDER_OPENAI, utility: false)
    name = AiCredential.normalize_provider(provider)
    name.present? && Lalabase::Llm::Factory.chat_provider_name(self, utility: utility) == name
  end

  # The configured write target is separate from the active search reader.
  def has_valid_embedding_configuration?(provider = Lalabase::Llm::Factory.embedding_provider_name(self))
    provider.present? && provider == Lalabase::Llm::Factory.embedding_provider_name(self) &&
      Lalabase::Llm::Factory.embedding_failure(self).nil?
  end

  # UI gate for advertising AI features (buttons, checkboxes, CTAs): a surface
  # may only OFFER an AI action when the org has opted in (GDPR gate) AND a
  # usable configuration exists. Deliberately distinct from ai_enabled? —
  # "enabled but unconfigured" should surface setup hints, not feature buttons,
  # and has_valid_ai_configuration? alone advertised features to orgs that
  # never opted in ("offer, then refuse" UX the review flagged).
  def ai_available?(provider = AiCredential::PROVIDER_OPENAI)
    return false unless ai_enabled?

    # !! because has_valid_ai_configuration? can return nil (safe-navigation
    # branches inside) — view gates and specs rely on a real boolean.
    !!has_valid_ai_configuration?(provider)
  end

  # The provider this org's CHAT lane actually routes to. Delegated to the
  # factory that performs the routing rather than re-derived here: the drift
  # warning at Lalabase::Llm::Factory.chat_provider_name ("deriving it twice
  # would let the legal notice drift from the actual routing decision") applies
  # to the gate word for word — a gate answering for a different provider than
  # the request will reach is the "button lies" failure mode.
  def chat_provider_name
    Lalabase::Llm::Factory.chat_provider_name(self)
  end

  # Availability is a rendering cache only. A reload replaces the attributes
  # and associations, but Rails leaves arbitrary instance variables intact.
  after_save :clear_ai_availability

  def reload(...)
    super.tap { clear_ai_availability }
  end

  # Feature-keyed availability: "can this org use THIS feature?" — the question the
  # provider-keyed gates could not express (plan §3), because the answer hangs on
  # three axes: LANE (chat and embeddings route independently), TIER (a utility path
  # runs on the package's fast tier, every other chat path on the org's chosen
  # one) and CAPABILITY (can that provider do the lane).
  # Every surface that approximated one of them built its own answer; this is the one
  # answer, and Lalabase::Llm::Factory.for_feature routes on the same registry row.
  #
  # Returns an Availability result, not a boolean, so a surface can NAME the reason
  # instead of silently withholding a button (plan E4). An unknown key raises
  # KeyError — a typo in a gate must not read as "not available".
  #
  # MEMOISED per instance (plan §7.6): a gate this convenient migrates into row
  # partials, and each resolution can hit AiCredential.active_for_provider
  # (Rails.cache → a Solid-Cache SELECT in production). The #368 lesson is why the
  # ANSWER is cached and not the resolver — Pundit memoised the policy INSTANCE, not
  # its answer, so the N+1 survived a guard spec. Lifetime is this object: a state
  # change within the same request needs a reloaded record, and the seam's own
  # fail-closed gates (§7.3) are what make that safe rather than merely stale.
  # @return [Lalabase::Llm::FeatureRegistry::Availability]
  def ai_available_for?(feature_key)
    @ai_availability ||= {}
    @ai_availability[feature_key.to_sym] ||= Lalabase::Llm::FeatureRegistry.resolve(feature_key, self)
  end

  # KI-Pakete P3 REMOVED ai_configured_for_chat? — "the configuration half of the
  # chat question, without the opt-in half". Its four callers (TicketSummaryService
  # plus the three summary entries in tickets/_ticket_content_for_frame) now ask
  # ai_available_for?(:ticket_summary).
  #
  # It was not merely redundant, it was WRONG for them: it derived the org's own
  # chat rung, while :ticket_summary is a utility path that routes on the package's
  # fast tier. With the two rungs on different credentials the answers diverged
  # in both directions — reproduced in the "the gate follows the rung the summary
  # routes on" pair in spec/services/ticket_summary_service_spec.rb.
  #
  # The narrower question was justified by keeping :ai_disabled and :no_api_key
  # apart, and that still holds — it just belongs to the CALLER now
  # (TicketSummaryService#unavailable_status maps the registry's reason), because
  # only the caller knows how many states its surface can render.

  # Get masked version of organisation's AI token for display purposes
  #
  # @return [String, nil] Masked token showing only prefix and last 8 characters
  def masked_ai_token
    return nil if ai_access_token.blank?

    case AiCredential.normalize_provider(ai_provider)
    when AiCredential::PROVIDER_OPENAI
      "sk-#{'*' * 40}#{ai_access_token.last(8)}"
    when AiCredential::PROVIDER_ANTHROPIC
      "sk-ant-#{'*' * 80}#{ai_access_token.last(8)}"
    else
      '*' * 40 + ai_access_token.last(8)
    end
  end

  # Get AI usage statistics for this organisation
  #
  # @param days [Integer] Number of days to look back (default: 30)
  # @return [Hash] Hash with provider names as keys and token counts as values
  def ai_usage_stats(days = 30)
    ai_usages.recent(days).group(:provider).sum(:tokens_used)
  end

  # Monthly AI quota ledger for this org (gate decision + consumption UI).
  # Effective budget/buffer resolve the per-org override over the SystemSetting
  # default inside the ledger.
  # The two outcomes ai_connection_status may hold (L10). Constants rather than a DB
  # enum: the column answers ONE question with a closed set, and a string enum in
  # PostgreSQL would need a migration for a state we might add on a Tuesday. NULL is the
  # third state and deliberately has no constant — "never tested" is the absence of an
  # outcome, not an outcome, and giving it a name invites writing it.
  AI_CONNECTION_OK = 'ok'
  AI_CONNECTION_FAILED = 'failed'

  # True only for an access somebody has actually tried AND that answered. The access
  # card needs all three states apart: never tested, working, broken — collapsing the
  # first two into "not failed" is what made the hub card unable to warn (§3.2).
  def ai_connection_ok?
    ai_connection_status == AI_CONNECTION_OK
  end

  def ai_connection_failed?
    ai_connection_status == AI_CONNECTION_FAILED
  end

  def ai_connection_never_tested?
    ai_connection_checked_at.nil?
  end

  def ai_quota_ledger(now: Time.current)
    Lalabase::Llm::QuotaLedger.for(self, now: now)
  end

  private

  def clear_ai_availability
    @ai_availability = nil
  end

  def normalize_ai_provider
    self.ai_provider = AiCredential.normalize_provider(ai_provider)
  end

  # A foreign project is out of reach of every reader of this column, an
  # archived one would be an inbox that takes nothing from the first moment.
  def meeting_inbox_project_usable
    return if meeting_inbox_project_id.nil?

    project = ActsAsTenant.with_tenant(self) { projects.find_by(id: meeting_inbox_project_id) }
    errors.add(:meeting_inbox_project_id, :not_usable) if project.nil? || project.archived?
  end
end
