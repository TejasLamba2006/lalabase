# frozen_string_literal: true

module Api
  module V1
    class TicketsController < BaseController
      include Api::V1::ReadableTicket
      include Api::V1::ReadableProject

      idempotent :create, :update, :changes

      # Raised while the paging options are read, before any ticket is looked
      # up: the 422 does not depend on whether the ticket exists.
      rescue_from Tickets::Reading::InvalidOption, with: :invalid_paging

      SHOW_PRELOAD = %i[creator assignees].freeze

      MAX_PER_PAGE = 100
      DEFAULT_PER_PAGE = 25

      # Maps an actor Result#code to an HTTP status. Unknown/legacy codes fall
      # back to 422 — the historical behaviour for any actor failure — so this is
      # purely additive: only the listed codes get a more precise status.
      ACTOR_ERROR_STATUS = {
        validation_failed: :unprocessable_entity,
        not_member: :forbidden,
        conflict: :conflict,
        stale_object: :conflict
      }.freeze

      # The project opens through the gate of every project door (ReadableProject):
      # one 404 for a project that is missing, beyond the token or closed to its owner.
      # Until 2026-12-03 this asked ProjectPolicy#show?, which is wider (a role that
      # reads every project passes it where a grant shuts its holder out) and answered
      # 403 for a project that exists.
      def index
        project = readable_project(params[:project_id])

        ActsAsTenant.with_tenant(project.organisation) do
          # Filtering/ordering/pagination is shared with the MCP list_tickets tool
          # via Tickets::Filter so the two surfaces cannot drift (cf. the shared
          # Tickets::Serializer). Authorization scoping stays here in the controller.
          filter = Tickets::Filter.new(params, current_user: current_user)
          scope = filter.ordered(filter.filtered(policy_scope(project.tickets)))
                        .includes(person_ref.including(:creator), person_ref.including(:assignees))

          render json: {
            data: filter.paginate(scope).map { |t| ticket_serializer.summary(t) },
            # available_statuses: the project's status keys, the source MCP
            # list_tickets names them from (REST R1), so a client filters by a
            # status the project actually has. None for a reader without the
            # tickets (Tickets::Filter#available_statuses).
            meta: { page: filter.page, per_page: filter.per_page, total: filter.total(scope),
                    available_statuses: filter.available_statuses(project) }
          }
        end
      end

      # POST /api/v1/projects/:project_id/tickets
      # The same gate; a project the owner opens and may not write in stays 403.
      def create
        project = readable_project(params[:project_id])

        ActsAsTenant.with_tenant(project.organisation) do
          authorize project.tickets.build, :create?

          result = Actors::SaveTicket.call(
            project: project,
            params: save_ticket_create_params,
            current_user: current_user
          )

          if result.success?
            render json: {
              data: ticket_serializer.full(result.resource),
              permissions: serialize_permissions(result.resource)
            }, status: :created
          else
            render_actor_failure(result)
          end
        end
      end

      # Without paging parameters `data` is what it always was (every readable
      # comment, no attachments); gboyke/lalabase-mcp reads it. Any one of them
      # switches to pages (REST R1). Either way the body also carries the
      # reader's `preferences` beside `data` (1.25.0).
      def show
        paging = paging_options
        with_readable_ticket(params[:id], preload: SHOW_PRELOAD) { |ticket| render_ticket(ticket, paging) }
      end

      # GET /api/v1/projects/:project_id/tickets/number/:number
      # The same answer as #show for the ticket of that number in that project.
      def by_number
        paging = paging_options
        with_readable_ticket_number(params[:project_id], params[:number], preload: SHOW_PRELOAD) do |ticket|
          render_ticket(ticket, paging)
        end
      end

      # PATCH /api/v1/tickets/:id
      # Allowed fields: status, assignee_ids (replace semantics). parent_id passes through so
      # the model answers it (Ticket#parent_unchanged): another parent is a 422, the current
      # one is no change, and nothing is dropped silently.
      #
      # The write runs under the ticket's row lock in the authorized project, as
      # the title write of POST /changes does (Tickets::Change#write_title):
      # SaveTicket looks the ticket up across the organisation, and a move after
      # the rights check let the write land in a project the caller may not
      # write. A ticket that left the project, or was deleted, is a 404, as if
      # never found. The status merges into the attributes read under the lock.
      def update
        with_readable_ticket(params[:id]) do |ticket, project|
          authorize ticket, :update?

          result = save_in_project(ticket, project)
          next render_actor_failure(result) unless result.success?

          render json: { data: locked_summary(project, ticket) }
        end
      end

      # POST /api/v1/tickets/:id/changes
      #
      # One change per request by the rule the MCP tool update_ticket changes by
      # (Tickets::Change, REST R3b): change[title], change[status], or
      # change[add_assignee_ids] and change[remove_assignee_ids] against the
      # current list. PATCH stays as it is: its assignee_ids REPLACE the list.
      #
      # Missing, foreign and unreadable tickets answer the same 404 whatever the
      # input, a ticket the token may not write the same 403: the input is read
      # after both, so a refusal of it only ever answers a caller who may write.
      # Only a body Rails cannot read comes first, a 400 for every ticket alike.
      def changes
        with_readable_ticket(params[:id]) do |ticket, project|
          authorize ticket, :update?

          change = Tickets::Change.parse(change_input, actor: current_user)
          next render_change_refusal(change) if change.refused?

          outcome = change.write(ticket: ticket, project: project)
          # It left the project, or was deleted, after the lookup: as if never found.
          raise ActiveRecord::RecordNotFound if outcome.gone?
          next render_change_failure(outcome) unless outcome.written?

          render json: { data: locked_summary(project, ticket) }
        end
      end

      def activities
        with_readable_ticket(params[:id]) do |ticket, project|
          return render json: { data: [], meta: pagination_meta(0) } unless ProjectPolicy.new(current_user, project).view_activities?

          relation = ticket.activities.includes(person_ref.including(:actor)).order(created_at: :desc)
          paged, total = paginate(relation)

          render json: {
            data: paged.map { |a| serialize_activity(a) },
            meta: pagination_meta(total)
          }
        end
      end

      # API 1.21 (tickets.embeds): include_embeds=true also lists the files embedded
      # in the description and in the comments the reader may read, one row per
      # file and text with embed_sgid and embed_sgids, the sgids of its nodes in
      # that text's description_html or body_html (Tickets::EmbeddedFiles), and
      # every row with url_expires_at and with what is known of its canvas (width,
      # height, decode_refused). Without it the rows have the fields they had.
      def attachments
        embeds = include_embeds?
        with_readable_ticket(params[:id]) do |ticket|
          docs = collect_attachments(ticket, include_embeds: embeds)
          render json: { data: docs }
        end
      end

      private

      def render_ticket(ticket, paging)
        render json: { data: ticket_data(ticket, paging), permissions: serialize_permissions(ticket),
                       preferences: serialize_preferences }
      end

      # How the reader chose to see a ticket's timeline on the web (preferences,
      # tickets, timeline order), so a client shows the comments in the same
      # order (API 1.25.0). The rule is User::PreferenceStore's alone: every value
      # but the reversed one reads oldest first, as on the web's ticket page.
      def serialize_preferences
        { timeline_order: current_user.preference_store.prefers_reverse_timeline? ? 'newest_first' : 'oldest_first' }
      end

      # The pages come from Tickets::Reading, shared with MCP get_ticket, without
      # its caps: REST hands descriptions and comments out whole.
      def ticket_data(ticket, paging)
        return ticket_serializer.full(ticket) if paging.nil?

        reading = Tickets::Reading.new(serializer: ticket_serializer)
        ticket_serializer.full(ticket, posts: false)
                         .merge(reading.post_page(ticket, paging))
                         .merge(reading.attachment_page(ticket, paging.attachments_page))
      end

      # nil without any paging parameter. Above 50 comments per page REST refuses
      # where MCP clamps.
      def paging_options
        return nil unless Tickets::Reading.paging_requested?(params)

        args = Tickets::Reading::PAGING_KEYS.to_h { |key| [key.to_sym, params[key]] }
        Tickets::Reading.options(args, over_max: :refuse)
      end

      # include_embeds reads like the ticket view's switches in this controller: the
      # key switches, also without a value (`?include_embeds`, `?include_embeds=`),
      # and `true` or `false` count trimmed and in any case, JSON's booleans too.
      # Anything else is refused, a list or a hash too. Read before the ticket is
      # looked up, like the paging options: the 422 does not depend on whether the
      # ticket exists.
      def include_embeds?
        return false unless params.key?(:include_embeds)

        value = params[:include_embeds]
        return value if [true, false].include?(value)

        case value.nil? ? '' : (value.is_a?(String) && value.strip.downcase)
        when '', 'true' then true
        when 'false' then false
        else raise Tickets::Reading::InvalidOption, embeds_switch_refusal(value)
        end
      end

      # In the language of the token's owner. A text or a number is quoted back by
      # its start only, as ListPaging.strict_number does; a list or an object is
      # named by its kind, since its inspect shows Ruby's insides
      # (ActionController::Parameters and whether it was permitted).
      def embeds_switch_refusal(value)
        case value
        when String, Numeric
          I18n.t('services.ticket_embeds.invalid_value', shown: value.to_s.truncate(ListPaging::QUOTED_LENGTH).inspect)
        when Array then I18n.t('services.ticket_embeds.invalid_list')
        else I18n.t('services.ticket_embeds.invalid_object')
        end
      end

      def invalid_paging(exception)
        render_error(error: 'invalid_input', code: 'invalid_input', message: exception.message,
                     status: :unprocessable_content)
      end

      # Renders an actor failure Result. The machine-readable code becomes both
      # the `error` field and (via ACTOR_ERROR_STATUS) the HTTP status, so a
      # client can distinguish validation (422) from a conflict (409) etc.;
      # Api::V1::ErrorBody adds the class (`code`) and, for a refusal, `reason`.
      def render_actor_failure(result)
        render_error(error: result.code, errors: result.errors,
                     status: ACTOR_ERROR_STATUS.fetch(result.code, :unprocessable_entity))
      end

      # --- Create helpers --------------------------------------------------

      def ticket_create_params
        @ticket_create_params ||= params.require(:ticket).permit(
          :title, :summary, :ticket_type, :description, :parent_id,
          assignee_ids: [],
          custom_attributes: {}
        ).to_h.symbolize_keys
      end

      # Maps the API create whitelist onto the params hash Actors::SaveTicket
      # expects (it assign_attributes-es everything except assignee_ids). Routing
      # creation through the same write seam as the web UI keeps assignee sync,
      # activity tracking and embeddings consistent across both paths.
      def save_ticket_create_params
        attrs = ticket_create_params
        mapped = {
          title: attrs[:title],
          summary: attrs[:summary],
          ticket_type: attrs[:ticket_type].presence || 'support',
          custom_attributes: attrs[:custom_attributes].presence || {}
        }
        mapped[:content] = attrs[:description] if attrs[:description].present?
        mapped[:assignee_ids] = attrs[:assignee_ids] if attrs[:assignee_ids]
        # parent_id is attacker-controllable; the Ticket model validations guard it (as for
        # the web path), not here: the parent is in the same project (so never in another
        # tenant), and a saved ticket's parent is fixed.
        mapped[:parent_id] = attrs[:parent_id] if attrs[:parent_id].present?
        mapped
      end

      # --- Update helpers --------------------------------------------------

      def update_params
        permitted = params.require(:ticket).permit(:status, :parent_id, assignee_ids: [])
        # Use to_h.symbolize_keys so we can introspect with .key?
        permitted.to_h.symbolize_keys
      end

      # Maps the API update whitelist (status, assignee_ids, parent_id) onto SaveTicket params.
      # status is merged into custom_attributes (preserving the other keys), as the
      # previous apply_status_change did. assignee_ids is forwarded only when the
      # client sent the key, so a status-only update leaves assignees untouched
      # while an explicit [] still clears them (SaveTicket treats [] as "remove all").
      # Current.user wraps the whole transaction: the activities are written on
      # commit and name Current.user, and this commit comes after SaveTicket's
      # own with_actor_context restored the previous value (as write_title).
      def save_in_project(ticket, project)
        Current.set(user: current_user) do
          Ticket.transaction do
            Embeddings::SourceChanges.join(project.organisation_id)
            locked = locked_ticket(project, ticket)
            Actors::SaveTicket.call(project: project, params: save_ticket_update_params(locked), id: locked.id,
                                    current_user: current_user)
          end
        end
      end

      # The write released its lock. Keep the authorized project boundary while
      # reading the response, including the serializer's associations: a move
      # that won the race is a 404, and a later move waits for us.
      def locked_summary(project, ticket)
        Ticket.transaction { ticket_serializer.summary(locked_ticket(project, ticket)) }
      end

      # The ticket that passed with_readable_ticket, read again under FOR UPDATE in
      # the authorized project. Gone from it (moved or deleted): RecordNotFound, a 404.
      # Call inside a transaction, or the lock ends with the statement.
      def locked_ticket(project, ticket)
        project.tickets.lock.find(ticket.id)
      end

      def save_ticket_update_params(ticket)
        attrs = update_params
        mapped = {}
        mapped[:custom_attributes] = (ticket.custom_attributes || {}).merge('status' => attrs[:status].to_s) if attrs.key?(:status)
        mapped[:assignee_ids] = attrs[:assignee_ids] if attrs.key?(:assignee_ids)
        mapped[:parent_id] = attrs[:parent_id].presence if attrs.key?(:parent_id)
        mapped
      end

      # --- Change helpers --------------------------------------------------

      # The keys and values as they came: strong parameters would drop a list
      # where a text belongs and a key nobody permitted, and the rule refuses
      # both. A change that is no object is none at all. As they came, up to
      # Rails, which drops a JSON null from a list on the way into params: it
      # names nobody, so nobody is added or removed for it.
      def change_input
        input = params[:change]
        input.is_a?(ActionController::Parameters) ? input.to_unsafe_h : {}
      end

      # What the request alone decides: 422 invalid_input, in the form of the
      # comment's and the booking's refusals.
      def render_change_refusal(change)
        render_error(error: 'validation_failed',
                     errors: [I18n.t("services.ticket_change.#{change.refusal}", **change.refusal_details)],
                     status: :unprocessable_entity)
      end

      # What the project's state decides: 422 refused with its reason, which
      # `error` carries as it does for every other refused actor code. The code
      # is named: Api::V1::ErrorBody reads a `validation_failed` as invalid input,
      # and here the input was fine. A failure the rule does not name answers
      # 500 without a text, which may be an exception's.
      def render_change_failure(outcome)
        return render_error(error: 'internal_error', status: :internal_server_error) if outcome.unexpected?

        render_error(error: outcome.reason, code: 'refused', reason: outcome.reason,
                     errors: [I18n.t("services.ticket_change_failure.#{outcome.failure}"), *outcome.messages],
                     status: :unprocessable_entity)
      end

      # --- Pagination (ticket list filtering/ordering lives in Tickets::Filter) --
      # page_param/per_page_param are kept here because #activities also paginates
      # (a non-ticket relation), so they are not specific to the ticket-list query.

      def page_param
        [params[:page].to_i, 1].max
      end

      def per_page_param
        raw = params[:per_page].to_i
        return DEFAULT_PER_PAGE if raw <= 0

        [raw, MAX_PER_PAGE].min
      end

      # --- Serialization --------------------------------------------------

      # Shared ticket JSON shape, extracted to Tickets::Serializer so the API and
      # the MCP read tools cannot drift (D4). The web-only `permissions` block and
      # signed attachment URLs stay here in the controller.
      def ticket_serializer
        @ticket_serializer ||= Tickets::Serializer.new(current_user: current_user, person_ref: person_ref)
      end

      def serialize_permissions(ticket)
        project = ticket.project
        project_policy = ProjectPolicy.new(current_user, project)
        time_perm = current_user.time_session_permissions.backed_by_project_access.find_by(project: project)
        admin = current_user.account_admin_in?(project.organisation)

        {
          is_account_admin: admin,
          tickets: {
            read: project_policy.area_access?(:tickets, :read) || admin,
            write: project_policy.area_access?(:tickets, :write) || admin
          },
          documents: {
            read: project_policy.area_access?(:documents, :read) || admin,
            write: project_policy.area_access?(:documents, :write) || admin
          },
          posts: {
            can_create: project_policy.area_access?(:tickets, :write) || admin,
            can_update_own: project_policy.area_access?(:tickets, :write) || admin,
            can_destroy_own: project_policy.area_access?(:tickets, :write) || admin
          },
          time_sessions: serialize_time_session_permissions(time_perm, admin),
          activities: { read: project_policy.view_activities? || admin }
        }
      end

      def paginate(relation)
        page = page_param
        per = per_page_param
        total = relation.count
        paged = relation.limit(per).offset((page - 1) * per).to_a
        [paged, total]
      end

      def pagination_meta(total)
        { page: page_param, per_page: per_page_param, total: total }
      end

      def serialize_activity(activity)
        {
          id: activity.id,
          key: activity.key,
          action: activity.action,
          actor: person_ref.call(activity.actor, id: activity.actor_id),
          parameters: activity.parameters,
          attribute_changes: activity.attribute_changes,
          created_at: activity.created_at.iso8601
        }
      end

      # How long a row's signed url opens the file at least. At most twice that:
      # the url is the same for every answer within a slot of this length and dies
      # at the end of the next one (SlotSignedUrl).
      SIGNED_URL_LIFETIME = 5.minutes

      # When every url of this answer stops opening its file. Read once, so a slot
      # that turns while the rows are built does not give one answer two moments.
      def url_expires_at
        @url_expires_at ||= SlotSignedUrl.expires_at(lifetime: SIGNED_URL_LIFETIME)
      end

      # Every row signs a download that needs no session, so a row listed here is a
      # file handed out: the comments come from readable_by, and an embedded file
      # only from a text of the ticket or of one of those comments.
      def collect_attachments(ticket, include_embeds: false)
        documents = []

        # Direct ticket attachments via TicketDocument.
        ticket.ticket_documents.includes(ticket_document_file_attachment: :blob).find_each do |td|
          blob = td.ticket_document_file&.blob
          next unless blob

          documents << build_attachment(blob, td.ticket_document_file, attached_to: 'ticket', drawn: include_embeds)
        end
        documents.concat(embedded_files(ticket, attached_to: 'ticket')) if include_embeds

        # Comment attachments via PostDocument, the same rows Tickets::Serializer
        # counts as attachments_count. This used to read post.attachments, the
        # has_many_attached NOTHING in the app writes, so the list answered "none" for
        # every comment that had a file while #show reported a real count — one API,
        # two answers to the same question. Preloaded, because one read per
        # readable comment was an N+1. Comments come in id order (find_each), the
        # files of one comment in id order as before; neither is creation order.
        posts = ticket.posts.readable_by(current_user, ticket.organisation)
                      .includes(post_documents: { post_document_file_attachment: :blob })
        posts = posts.with_rich_text_content_and_embeds if include_embeds
        posts.find_each do |post|
          post.post_documents.sort_by(&:id).each do |pd|
            blob = pd.post_document_file&.blob
            next unless blob

            documents << build_attachment(blob, pd.post_document_file,
                                          attached_to: 'post', parent_id: post.id, drawn: include_embeds)
          end
          documents.concat(embedded_files(post, attached_to: 'post', parent_id: post.id)) if include_embeds
        end

        # With the switch every row names embed_sgid and embed_sgids, null on an
        # attached file.
        documents.each { |row| row.reverse_merge!(embed_sgid: nil, embed_sgids: nil) } if include_embeds
        documents
      end

      # The files embedded in the text of a ticket or a comment, after the files
      # attached to it, one row per file in the order of its first node. `id` is
      # the Active Storage attachment's, as on every other row of this list.
      # embed_sgid is the sgid of the file's first node, embed_sgids the sgids of
      # all its nodes (Tickets::EmbeddedFiles::Entry). Per TEXT: a file that two
      # texts of the ticket hold is a row under each, with the same sgids.
      def embedded_files(record, attached_to:, parent_id: nil)
        Tickets::EmbeddedFiles.call(rich_text: record.rich_text_content).map do |embed|
          build_attachment(embed.blob, embed.attachment, attached_to: attached_to, parent_id: parent_id, drawn: true)
            .merge(embed_sgid: embed.sgid, embed_sgids: embed.sgids)
        end
      end

      # drawn: the caller asked with include_embeds, so the row may end up decoded
      # for a screen and names what that takes: until when the url opens the file,
      # and what is known of the image's canvas (MediaLimits::KnownCanvas; the web
      # shows a placeholder where decode_refused is true). The url is the original
      # either way, never a variant.
      def build_attachment(blob, attachment_proxy, attached_to:, parent_id: nil, drawn: false)
        row = {
          id: attachment_proxy.id,
          filename: blob.filename.to_s,
          content_type: blob.content_type,
          byte_size: blob.byte_size,
          attached_to: attached_to,
          parent_id: parent_id,
          # Signed for the service itself (no Rails redirect), so that the API
          # client can access it without a browser session; the same string for
          # every answer within a slot, so a client can keep what it loaded.
          url: SlotSignedUrl.call(blob: blob, expires_at: url_expires_at),
          created_at: blob.created_at.iso8601
        }
        return row unless drawn

        canvas = MediaLimits::KnownCanvas.of(blob)
        row.merge(url_expires_at: url_expires_at.iso8601,
                  width: canvas.width, height: canvas.height, decode_refused: canvas.refused)
      end

      def serialize_time_session_permissions(perm, admin)
        if admin
          {
            can_view_own: true, can_view_all: true,
            can_create_own: true,
            can_edit_own: true, can_edit_all: true,
            can_delete_own: true, can_delete_all: true
          }
        elsif perm
          {
            can_view_own: perm.can_view_own?, can_view_all: perm.can_view_all?,
            can_create_own: perm.can_create_own?,
            can_edit_own: perm.can_edit_own?, can_edit_all: perm.can_edit_all?,
            can_delete_own: perm.can_delete_own?, can_delete_all: perm.can_delete_all?
          }
        else
          {
            can_view_own: false, can_view_all: false,
            can_create_own: false,
            can_edit_own: false, can_edit_all: false,
            can_delete_own: false, can_delete_all: false
          }
        end
      end
    end
  end
end
