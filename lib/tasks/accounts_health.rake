# frozen_string_literal: true

# Cross-family sync health report for connected providers (Plaid today, easily
# extended). Per-family list of PlaidItems with status / last-sync age, plus
# per-investment-account latest-holding/latest-entry freshness, and a tail
# summary of items in unusual states (requires_update, scheduled_for_deletion,
# failed syncs in window, stuck-syncing).
#
# Examples:
#   bin/rails accounts:health
#   bin/rails 'accounts:health[stale_days=14,window_hours=24,format=json]'
#
# Args (named or positional key=value):
#   stale_days     - flag investment accounts whose latest holding is older
#                    than N days (default 7).
#   window_hours   - lookback window for "recent failed syncs" (default 24).
#   format         - "text" (default) or "json".

namespace :accounts do
  desc "Cross-family sync health report (PlaidItem status, last sync, holding freshness)."
  task :health, [ :stale_days, :window_hours, :format ] => :environment do |_, args|
    kv = {}
    [ args[:stale_days], args[:window_hours], args[:format] ].each do |raw|
      next unless raw.is_a?(String) && raw.include?("=")
      k, v = raw.split("=", 2)
      kv[k.to_s] = v
    end

    fetch = ->(sym_key, str_key, default = nil) do
      raw = kv.key?(str_key) ? kv[str_key] : args[sym_key]
      raw = nil if raw.is_a?(String) && raw.include?("=")
      raw.presence || default
    end

    stale_days   = fetch.call(:stale_days, "stale_days", 7).to_i
    window_hours = fetch.call(:window_hours, "window_hours", 24).to_i
    format       = fetch.call(:format, "format", "text").to_s.downcase
    format = "text" unless %w[text json].include?(format)

    now = Time.current

    families_report = Family.order(:id).map do |family|
      items_report = family.plaid_items.order(:name, :institution_id).map do |item|
        last_sync = item.syncs.order(created_at: :desc).first
        accounts_report = item.plaid_accounts.where(plaid_type: "investment").order(:name).map do |pa|
          account = pa.linked_account || pa.account
          next nil unless account
          next nil if account.status.to_s == "disabled"
          latest_holding = account.holdings.order(date: :desc).first
          latest_entry   = account.entries.order(date: :desc).first
          holding_age_days = latest_holding ? (Date.current - latest_holding.date).to_i : nil
          {
            account_id: account.id,
            name: pa.name,
            mask: pa.mask,
            latest_holding_date: latest_holding&.date,
            latest_holding_age_days: holding_age_days,
            latest_entry_date: latest_entry&.date,
            stale: holding_age_days.is_a?(Integer) && holding_age_days > stale_days,
            no_holdings: latest_holding.nil?
          }
        end.compact

        {
          plaid_item_id: item.id,
          name: item.name,
          institution_id: item.institution_id,
          status: item.status.to_s,
          scheduled_for_deletion: item.scheduled_for_deletion,
          last_sync_id: last_sync&.id,
          last_sync_status: last_sync&.status,
          last_sync_at: last_sync&.created_at,
          last_sync_age_seconds: last_sync ? (now - last_sync.created_at).to_i : nil,
          last_sync_error: (last_sync.respond_to?(:error) ? last_sync.error.presence : nil),
          investment_accounts: accounts_report
        }
      end

      {
        family_id: family.id,
        members: family.users.pluck(:email),
        plaid_items: items_report
      }
    end

    summary = {
      generated_at: now.iso8601,
      stale_days_threshold: stale_days,
      window_hours: window_hours,
      counts: {
        plaid_items_total: PlaidItem.count,
        requires_update: PlaidItem.where(status: :requires_update).count,
        scheduled_for_deletion: PlaidItem.where(scheduled_for_deletion: true).count,
        failed_syncs_in_window: Sync.where(status: "failed").where("created_at > ?", window_hours.hours.ago).count,
        stuck_syncing: Sync.where(status: "syncing").where("created_at < ?", 1.hour.ago).count,
        stale_investment_accounts: families_report.sum { |f| f[:plaid_items].sum { |pi| pi[:investment_accounts].count { |a| a[:stale] } } },
        accounts_with_no_holdings: families_report.sum { |f| f[:plaid_items].sum { |pi| pi[:investment_accounts].count { |a| a[:no_holdings] } } }
      }
    }

    if format == "json"
      puts JSON.pretty_generate(summary: summary, families: families_report)
      next
    end

    fmt_age = ->(seconds) do
      return "NEVER" unless seconds
      if seconds < 3600 then "#{seconds / 60}m ago"
      elsif seconds < 86_400 then "#{(seconds / 3600.0).round(1)}h ago"
      else "#{(seconds / 86_400.0).round(1)}d ago"
      end
    end

    puts "Sync health check @ #{now.strftime('%Y-%m-%d %H:%M %Z')}  (stale_days=#{stale_days}, window_hours=#{window_hours})"
    puts "=" * 110

    families_report.each do |fam|
      members = fam[:members].any? ? fam[:members].join(", ") : "(no users)"
      puts "\nFamily #{fam[:family_id]}  members: #{members}"

      if fam[:plaid_items].empty?
        puts "  (no plaid items)"
        next
      end

      fam[:plaid_items].each do |pi|
        sched = pi[:scheduled_for_deletion] ? " [scheduled_for_deletion]" : ""
        last_sync_str = pi[:last_sync_status] ? "last_sync=#{pi[:last_sync_status]}  #{fmt_age.call(pi[:last_sync_age_seconds])}" : "last_sync=NEVER"
        error_str = pi[:last_sync_error].present? ? "  ERROR=#{pi[:last_sync_error].to_s[0, 120]}" : ""
        puts "  #{pi[:name].to_s.ljust(40)} inst=#{pi[:institution_id].to_s.ljust(12)} status=#{pi[:status].ljust(18)}#{sched}  #{last_sync_str}#{error_str}"

        pi[:investment_accounts].each do |a|
          h_str = a[:no_holdings] ? "NO HOLDINGS" : "latest_holding=#{a[:latest_holding_date]} (#{a[:latest_holding_age_days]}d ago)"
          tx_str = a[:latest_entry_date] ? "latest_entry=#{a[:latest_entry_date]}" : "no entries"
          flag = a[:stale] ? "  ⚠ STALE" : ""
          puts "      ↳ #{a[:name].to_s.ljust(40)} mask=#{a[:mask].inspect.ljust(8)}  #{h_str}  #{tx_str}#{flag}"
        end
      end
    end

    puts "\n" + ("=" * 110)
    puts "Summary:"
    summary[:counts].each { |k, v| puts "  #{k}: #{v}" }
  end
end
