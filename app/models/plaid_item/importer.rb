class PlaidItem::Importer
  def initialize(plaid_item, plaid_provider:)
    @plaid_item = plaid_item
    @plaid_provider = plaid_provider
  end

  def import
    fetch_and_import_item_data
    fetch_and_import_accounts_data
  rescue Plaid::ApiError => e
    handle_plaid_error(e)
  end

  private
    attr_reader :plaid_item, :plaid_provider

    # All errors that should halt the import should be re-raised after handling
    # These errors will propagate up to the Sync record and mark it as failed.
    def handle_plaid_error(error)
      error_body = JSON.parse(error.response_body)

      case error_body["error_code"]
      when "ITEM_LOGIN_REQUIRED"
        plaid_item.update!(status: :requires_update)
      else
        raise error
      end
    end

    def fetch_and_import_item_data
      item_data = plaid_provider.get_item(plaid_item.access_token).item
      institution_data = plaid_provider.get_institution(item_data.institution_id).institution

      plaid_item.upsert_plaid_snapshot!(item_data)
      plaid_item.upsert_plaid_institution_snapshot!(institution_data)
    end

    def fetch_and_import_accounts_data
      snapshot = PlaidItem::AccountsSnapshot.new(plaid_item, plaid_provider: plaid_provider)

      PlaidItem.transaction do
        snapshot.accounts.each do |raw_account|
          if duplicate_of_existing_family_account?(raw_account)
            purge_local_duplicate(raw_account)
            next
          end

          plaid_account = plaid_item.plaid_accounts.find_or_initialize_by(
            plaid_id: raw_account.account_id
          )

          PlaidAccount::Importer.new(
            plaid_account,
            account_snapshot: snapshot.get_account_data(raw_account.account_id)
          ).import
        end

        # Once we know all data has been imported, save the cursor to avoid re-fetching the same data next time
        plaid_item.update!(next_cursor: snapshot.transactions_cursor)
      end
    end

    # Joint accounts (e.g. spouses sharing a brokerage) appear on every login
    # that has consent for them, so Plaid returns them under each PlaidItem.
    # Treat a raw account as a duplicate when another PlaidItem in the same
    # family + same institution already has a PlaidAccount with the same mask.
    # The earliest-added item wins; later items skip the overlap.
    def duplicate_of_existing_family_account?(raw_account)
      mask = raw_account.mask.to_s
      return false if mask.empty?
      return false if plaid_item.institution_id.blank?

      PlaidAccount
        .joins(:plaid_item)
        .where(plaid_items: {
          family_id: plaid_item.family_id,
          institution_id: plaid_item.institution_id,
          scheduled_for_deletion: false
        })
        .where.not(plaid_items: { id: plaid_item.id })
        .where(mask: mask)
        .exists?
    end

    # Removes a duplicate PlaidAccount that was synced into this item before
    # the dedupe guard existed (or before consent narrowed). Destroys the
    # linked Account too, since it was a duplicate of one under another item.
    def purge_local_duplicate(raw_account)
      existing = plaid_item.plaid_accounts.find_by(plaid_id: raw_account.account_id)
      return unless existing

      Rails.logger.info(
        "PlaidItem::Importer: skipping duplicate (plaid_id=#{raw_account.account_id} " \
        "mask=#{raw_account.mask} institution=#{plaid_item.institution_id}) " \
        "already present under another item in family #{plaid_item.family_id}"
      )

      linked = existing.current_account
      existing.destroy!
      linked&.destroy!
    end
end
