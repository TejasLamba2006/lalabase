# frozen_string_literal: true

# app/services/actors/save_ticket.rb
#
# Tier-2 actor: owns #call because assignee and document sync run OUTSIDE the
# ticket transaction. It reuses the shared BaseActor helpers (with_error_mapping,
# with_actor_context, success/failure, enqueue_after_commit) instead of the Tier-1
# #perform template.
#
# The two cohesive side-effect blocks live in their own collaborators:
# TicketDocumentSync (pure DB step, returns created docs so this actor schedules
# their processing jobs) and TicketAssignmentSync (assignee delta + subscriptions
# + activity tracking). The actor orchestrates: the check of the files, the ticket
# write, then the syncs.

module Actors
  class SaveTicket < BaseActor
    # Keys of the form that are no attributes of the ticket: synced after its write.
    SYNCED_KEYS = %i[assignee_ids subscriber_ids ticket_document_files remove_document_ids].freeze

    def initialize(project:, params:, current_user:, id: nil)
      super()
      @project = project
      @ticket = find_or_new_ticket(project, params, id)
      @ticket_params = params
      @current_user = current_user
    end

    def record
      @ticket
    end

    def call
      with_error_mapping do
        with_actor_context do
          assignee_ids = nil
          is_new_ticket = !@ticket.persisted?
          files = checked_files

          ActiveRecord::Base.transaction do
            Embeddings::SourceChanges.join
            if check_current_user
              assignee_ids = @ticket_params[:assignee_ids]
              attributes = @ticket_params.except(*SYNCED_KEYS)

              if @ticket.id.present?
                @ticket.updater = @current_user
                @ticket.update!(attributes)
              else
                @ticket.creator = @current_user
                @ticket.assign_attributes(attributes)
                @ticket.save!
              end
            end
          end

          # Side-effects run after the ticket transaction has committed.
          enqueue_embedding_processing if @ticket.create_embeddings?
          # The files last: where storing them fails, only their change is missing.
          TicketAssignmentSync.call(ticket: @ticket, assignee_ids: assignee_ids, is_new_ticket: is_new_ticket) if assignee_ids
          subscribe_additional_users if is_new_ticket
          sync_documents(files)

          success(@ticket)
        end
      end
    end

    private

    # Check ticket access in bulk. Only rows that were actually added get an
    # activity, so a duplicate of a creator or assignee subscription adds none.
    def subscribe_additional_users
      ids = Array(@ticket_params[:subscriber_ids]).compact_blank
      return if ids.empty?

      users = @project.assignable_users.where(id: ids).index_by(&:id)
      added = NotificationSubscription.add_followers(user_ids: users.keys, item: @ticket, subscribed_by: @current_user)
      added.each do |id|
        @ticket.track_subscriber_added(users.fetch(id)) unless id == @current_user.id
      end
    end

    def check_current_user
      member = @current_user.present? && @current_user.member_of_organisation?(@project.organisation)
      raise ActorError.new(I18n.t('services.actors.not_member'), code: :not_member) unless member

      true
    end

    # The files are stored after the ticket commits, so they are checked before it is
    # written (FileUploads::Batch): a refusal after the commit left a saved ticket that the
    # person created a second time. A refusal shows the form as it was sent: its values
    # go onto the record, unsaved, as a failed validation leaves them. Not the tags:
    # Taggable#tag_list= writes them at once on a stored record (the controller hands
    # them to the form).
    def checked_files
      FileUploads::Batch.call(context: :ticket, files: @ticket_params[:ticket_document_files])
    rescue FileUploads::Batch::Refused
      @ticket.assign_attributes(@ticket_params.except(*SYNCED_KEYS, :tag_list))
      raise
    end

    # TicketDocumentSync is a pure DB step that returns the documents it created;
    # the actor owns the post-commit job enqueue (guard-checked boundary).
    def sync_documents(files)
      created = TicketDocumentSync.call(
        ticket: @ticket,
        remove_document_ids: @ticket_params[:remove_document_ids],
        document_files: files
      )
      created.each { |td| enqueue_after_commit { TicketDocumentProcessingJob.perform_later(td) } }
    end

    def find_or_new_ticket(project, ticket_params, id)
      # Find org-wide (tickets may move between projects of the org), but build a
      # new ticket under this specific project. The shared helper enforces the
      # tenant-safe lookup; the org-scoped find_scope keeps a foreign id from
      # resolving to another tenant's ticket.
      find_or_build(
        Ticket.where(organisation: project.organisation),
        id,
        ticket_params.except(*SYNCED_KEYS),
        build_scope: project.tickets
      )
    end

    def enqueue_embedding_processing
      enqueue_after_commit do
        EmbeddingProcessingJob.perform_later(
          record_class: Ticket,
          record_id: @ticket.id,
          fragment_association: :fragments
        )
      end
    end
  end
end
