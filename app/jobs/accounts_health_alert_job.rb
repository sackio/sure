# frozen_string_literal: true

# Daily health check that posts to an ATC webhook (or any HTTP endpoint) when
# Plaid sync gaps appear -- so Ben learns about a broken sync *before* tax time.
#
# Configured via env:
#   SYNC_HEALTH_WEBHOOK_URL   - HTTP POST endpoint (typically the ATC broker
#                               at http://192.168.1.168:3030/messages).
#   SYNC_HEALTH_WEBHOOK_TO    - ATC recipient (default "slack:U0NGEHS2J").
#   SYNC_HEALTH_WEBHOOK_FROM  - ATC sender (default "finance").
#   SYNC_HEALTH_STALE_DAYS    - default 3.
#   SYNC_HEALTH_WINDOW_HOURS  - default 24.
#
# No-op if SYNC_HEALTH_WEBHOOK_URL is blank.
class AccountsHealthAlertJob < ApplicationJob
  queue_as :scheduled

  def perform
    return unless ENV["SYNC_HEALTH_WEBHOOK_URL"].present?

    stale_days   = (ENV["SYNC_HEALTH_STALE_DAYS"] || 3).to_i
    window_hours = (ENV["SYNC_HEALTH_WINDOW_HOURS"] || 24).to_i

    problems = collect_problems(stale_days, window_hours)
    return if problems.empty?

    summary = "Sure sync health: #{problems.size} issue(s) detected (stale_days=#{stale_days}, window_hours=#{window_hours})"
    body = {
      from: ENV["SYNC_HEALTH_WEBHOOK_FROM"].presence || "finance",
      to: ENV["SYNC_HEALTH_WEBHOOK_TO"].presence || "slack:U0NGEHS2J",
      kind: "dm",
      priority: "warning",
      subject: "Sure sync health",
      content: summary + "\n\n```\n" + JSON.pretty_generate(problems) + "\n```"
    }
    post(body)
  rescue => e
    Rails.logger.error("[AccountsHealthAlertJob] #{e.class}: #{e.message}")
  end

  private

    def collect_problems(stale_days, window_hours)
      problems = []
      Family.find_each do |family|
        family.plaid_items.each do |item|
          last_sync = item.syncs.order(created_at: :desc).first
          if last_sync.nil?
            problems << { item: item.name, status: "never_synced" }
            next
          end
          if last_sync.status.to_s == "failed"
            problems << { item: item.name, status: "last_sync_failed", error: last_sync.try(:error).to_s[0, 200] }
          end
          if item.status.to_s == "requires_update"
            problems << { item: item.name, status: "requires_update" }
          end

          item.plaid_accounts.where(plaid_type: "investment").each do |pa|
            account = pa.linked_account || pa.account
            next unless account
            next if account.status.to_s == "disabled"

            latest = account.holdings.order(date: :desc).first
            if latest && (Date.current - latest.date).to_i > stale_days
              problems << { item: item.name, account: pa.name, status: "stale_holdings", latest: latest.date.to_s, age_days: (Date.current - latest.date).to_i }
            end
          end
        end
      end

      failed_recent = Sync.where(status: "failed").where("created_at > ?", window_hours.hours.ago).count
      if failed_recent > 0
        problems << { item: "(any)", status: "failed_syncs_in_window", count: failed_recent }
      end
      stuck = Sync.where(status: "syncing").where("created_at < ?", 1.hour.ago).count
      if stuck > 0
        problems << { item: "(any)", status: "stuck_syncing", count: stuck }
      end

      problems
    end

    def post(body)
      uri = URI.parse(ENV["SYNC_HEALTH_WEBHOOK_URL"])
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.read_timeout = 5
      http.open_timeout = 3
      req = Net::HTTP::Post.new(uri.request_uri, "Content-Type" => "application/json")
      req.body = body.to_json
      resp = http.request(req)
      Rails.logger.info("[AccountsHealthAlertJob] posted alert; status=#{resp.code}")
    end
end
