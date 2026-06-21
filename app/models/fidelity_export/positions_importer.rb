# frozen_string_literal: true

# Ingests a Fidelity positions JSON (produced by the unibrowse
# `extract_all_positions_with_lots` macro on fidelity.com) into Sure's
# Holding model. The export carries per-lot cost basis that Plaid does not
# return, and fills coverage gaps where Plaid yields zero holdings for
# Fidelity 401(k)/403(b) and certain brokerage accounts.
#
# Idempotent: re-running with the same JSON updates rows in place.
#
# Account matching:
#   1. mask = last 4 of `accountNumber` against PlaidAccount.mask scoped to
#      Fidelity PlaidItems in the target family (works for nearly every
#      Brokerage / IRA / 401k account).
#   2. Fallback by account-name keyword for WPS-style accounts whose Plaid
#      mask is unrelated to the Fidelity account number (e.g. Laura's
#      "BWH 403(B) PLAN" lives in Plaid as "MASS GENERAL BRIGHAM ERISA…").
#
# Cost basis is written with source="manual" + locked=true so Plaid syncs
# cannot overwrite it (Plaid usually has no basis at all).
module FidelityExport
  class PositionsImporter
    INSTITUTION_ID = "ins_12"
    DEFAULT_CURRENCY = "USD"
    MIN_VALUE_TO_IMPORT = 10.0 # skip empty/near-empty accounts

    # Account-name keyword fallbacks for accounts whose Plaid mask doesn't
    # match the Fidelity account-number last 4. Keys are normalized lowercase
    # substrings from the Fidelity export; values are substrings to look for
    # in the Sure PlaidAccount.name.
    NAME_FALLBACKS = {
      "bwh 403" => "mass general",
      "genedx"  => "genedx"
    }.freeze

    Result = Struct.new(:account_summaries, :unmatched, :skipped, :total_holdings, :total_basis, keyword_init: true) do
      def to_h
        {
          accounts: account_summaries,
          unmatched_accounts: unmatched,
          skipped_positions: skipped,
          total_holdings_written: total_holdings,
          total_cost_basis_imported: total_basis.to_f.round(2)
        }
      end
    end

    AccountSummary = Struct.new(:fidelity_account_name, :fidelity_account_number, :sure_account_id, :match_strategy, :holdings_written, :cost_basis_imported, keyword_init: true) do
      def to_h
        {
          fidelity_account: fidelity_account_name,
          fidelity_account_number: fidelity_account_number,
          sure_account_id: sure_account_id,
          match: match_strategy,
          holdings: holdings_written,
          cost_basis: cost_basis_imported.to_f.round(2)
        }
      end
    end

    def self.snapshot_date_from_filename(path)
      # Expect positions-{owner}-YYYY-MM-DD.json or positions-YYYY-MM-DD.json
      match = File.basename(path).match(/(\d{4}-\d{2}-\d{2})/)
      Date.parse(match[1]) if match
    end

    def initialize(json_path:, family:, snapshot_date: nil, dry_run: false, logger: Rails.logger)
      @json_path = json_path
      @family = family
      @snapshot_date = snapshot_date || self.class.snapshot_date_from_filename(json_path) || Date.current
      @dry_run = dry_run
      @logger = logger
    end

    def call
      data = JSON.parse(File.read(@json_path))
      account_summaries = []
      unmatched = []
      skipped = []
      total_holdings = 0
      total_basis = BigDecimal("0")

      Account.transaction do
        Array(data["accounts"]).each do |raw_account|
          summary = process_account(raw_account, unmatched: unmatched, skipped: skipped)
          next unless summary
          account_summaries << summary.to_h
          total_holdings += summary.holdings_written
          total_basis += summary.cost_basis_imported
        end

        raise ActiveRecord::Rollback if @dry_run
      end

      Result.new(
        account_summaries: account_summaries,
        unmatched: unmatched,
        skipped: skipped,
        total_holdings: total_holdings,
        total_basis: total_basis
      )
    end

    private

      def process_account(raw_account, unmatched:, skipped:)
        fidelity_name = raw_account["accountName"].to_s
        fidelity_num  = raw_account["accountNumber"].to_s

        sure_account, strategy = find_sure_account(fidelity_name, fidelity_num)

        unless sure_account
          unmatched << { fidelity_account: fidelity_name, account_number: fidelity_num, reason: "no_plaid_match" }
          @logger.warn("FidelityExport: no Sure account matches Fidelity '#{fidelity_name}' (##{fidelity_num})")
          return nil
        end

        positions = dedup_positions(raw_account["positions"])
        if positions.empty?
          skipped << { fidelity_account: fidelity_name, reason: "no_positions" }
          return nil
        end

        holdings_written = 0
        basis_imported = BigDecimal("0")

        positions.each do |position|
          result = upsert_holding(sure_account, position, skipped: skipped, fidelity_name: fidelity_name)
          next unless result
          holdings_written += 1
          basis_imported += result[:cost_basis_total]
        end

        AccountSummary.new(
          fidelity_account_name: fidelity_name,
          fidelity_account_number: fidelity_num,
          sure_account_id: sure_account.id,
          match_strategy: strategy,
          holdings_written: holdings_written,
          cost_basis_imported: basis_imported
        )
      end

      def find_sure_account(fidelity_name, fidelity_num)
        mask = fidelity_num.last(4)
        fidelity_items = @family.plaid_items.where(institution_id: INSTITUTION_ID)

        plaid_account = PlaidAccount
          .joins(:plaid_item)
          .where(plaid_items: { id: fidelity_items.select(:id) })
          .where(mask: mask)
          .first

        return [ resolve_account_for(plaid_account), "mask_last_4" ] if plaid_account

        # Name-keyword fallback for WPS-style accounts
        name_lower = fidelity_name.downcase
        NAME_FALLBACKS.each do |fid_keyword, plaid_keyword|
          next unless name_lower.include?(fid_keyword)

          plaid_account = PlaidAccount
            .joins(:plaid_item)
            .where(plaid_items: { id: fidelity_items.select(:id) })
            .where("LOWER(plaid_accounts.name) LIKE ?", "%#{plaid_keyword.downcase}%")
            .first

          return [ resolve_account_for(plaid_account), "name_keyword:#{fid_keyword}" ] if plaid_account
        end

        [ nil, nil ]
      end

      def resolve_account_for(plaid_account)
        return nil unless plaid_account
        plaid_account.linked_account || plaid_account.account
      end

      # Within an account, Fidelity returns each position twice — once as an
      # account-level row with lots=[] and again as a per-lot detailed row
      # (same symbol, same quantity). Prefer the lot-detailed row.
      def dedup_positions(raw_positions)
        by_symbol = {}
        Array(raw_positions).each do |p|
          next if p["rowType"] && p["rowType"] != "POSITION"
          sym = p["symbol"] || p["displayName"]
          next if sym.blank?

          existing = by_symbol[sym]
          if existing.nil?
            by_symbol[sym] = p
          elsif (existing["lots"] || []).empty? && !(p["lots"] || []).empty?
            by_symbol[sym] = p
          end
        end
        by_symbol.values
      end

      def upsert_holding(account, position, skipped:, fidelity_name:)
        ticker  = position["symbol"] || position["displayName"]
        qty     = to_d(position["quantity"])
        value   = to_d(position["currentValue"])
        price   = to_d(position["lastPrice"])
        avg_basis = to_d(position["avgCostBasis"])
        total_basis = to_d(position["totalCostBasis"])

        if value.nil? || value < MIN_VALUE_TO_IMPORT
          skipped << { fidelity_account: fidelity_name, symbol: ticker, reason: "below_value_threshold", value: value&.to_f }
          return nil
        end
        if qty.nil? || qty <= 0
          skipped << { fidelity_account: fidelity_name, symbol: ticker, reason: "no_quantity" }
          return nil
        end

        security = Security::Resolver.new(ticker).resolve
        if security.nil?
          skipped << { fidelity_account: fidelity_name, symbol: ticker, reason: "security_not_resolvable" }
          @logger.warn("FidelityExport: could not resolve security '#{ticker}' for #{fidelity_name}")
          return nil
        end

        # Derive price if Fidelity didn't include one
        price ||= (value / qty)

        holding = account.holdings.find_or_initialize_by(
          security_id: security.id,
          date: @snapshot_date,
          currency: DEFAULT_CURRENCY
        )

        # Don't clobber a user-locked cost_basis
        write_cost_basis = avg_basis.present? && avg_basis.positive? && !holding.cost_basis_locked?

        holding.assign_attributes(
          qty: qty,
          price: price,
          amount: value
        )
        if write_cost_basis
          holding.cost_basis = avg_basis
          holding.cost_basis_source = "manual"
          holding.cost_basis_locked = true
        end

        holding.save!

        { cost_basis_total: total_basis || BigDecimal("0") }
      end

      def to_d(value)
        return nil if value.nil?
        BigDecimal(value.to_s)
      rescue ArgumentError, TypeError
        nil
      end
  end
end
