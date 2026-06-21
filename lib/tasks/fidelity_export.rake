# frozen_string_literal: true

# Ingests Fidelity positions JSON exports (per-lot cost basis) into Sure.
# Source JSONs are produced by the unibrowse macro
# `extract_all_positions_with_lots` on fidelity.com.
#
# Examples:
#   bin/rails 'fidelity:ingest_positions[path=/tmp/positions-ben-2026-03-13.json,family_id=0d2398eb-be98-47f4-9dcf-8c19ceb41b99,dry_run=true]'
#   bin/rails 'fidelity:ingest_positions[path=/tmp/positions-ben-2026-03-13.json,family_id=0d2398eb-be98-47f4-9dcf-8c19ceb41b99,dry_run=false]'
#
# Args (named or positional key=value):
#   path        - absolute path to the positions JSON file (required)
#   family_id   - target Family UUID (required for multi-family installs)
#   snapshot_date - YYYY-MM-DD; defaults to the date embedded in the filename or today
#   dry_run     - default true; rolls back the transaction when set

namespace :fidelity do
  desc "Ingest a Fidelity positions JSON export into Sure (holdings + cost basis)."
  task :ingest_positions, [ :path, :family_id, :snapshot_date, :dry_run ] => :environment do |_, args|
    kv = {}
    [ args[:path], args[:family_id], args[:snapshot_date], args[:dry_run] ].each do |raw|
      next unless raw.is_a?(String) && raw.include?("=")
      k, v = raw.split("=", 2)
      kv[k.to_s] = v
    end

    fetch = ->(sym_key, str_key) do
      if kv.key?(str_key)
        kv[str_key]
      else
        v = args[sym_key]
        v.is_a?(String) && v.include?("=") ? nil : v
      end
    end

    path       = fetch.call(:path, "path").presence
    family_id  = fetch.call(:family_id, "family_id").presence
    snap_str   = fetch.call(:snapshot_date, "snapshot_date").presence
    dry_raw    = (kv["dry_run"] || args[:dry_run]).to_s.downcase

    if dry_raw.blank? || %w[1 true yes y].include?(dry_raw)
      dry_run = true
    elsif %w[0 false no n].include?(dry_raw)
      dry_run = false
    else
      puts({ ok: false, error: "invalid_argument", message: "dry_run must be one of: true/yes/1 or false/no/0" }.to_json)
      exit 1
    end

    if path.blank?
      puts({ ok: false, error: "missing_argument", message: "path is required" }.to_json)
      exit 1
    end
    unless File.exist?(path)
      puts({ ok: false, error: "file_not_found", path: path }.to_json)
      exit 1
    end

    if family_id.blank?
      # Auto-pick when exactly one family has a Fidelity PlaidItem
      candidates = Family.joins(:plaid_items).where(plaid_items: { institution_id: "ins_12" }).distinct
      if candidates.count == 1
        family = candidates.first
        puts "Auto-selected family_id=#{family.id}"
      else
        puts({ ok: false, error: "missing_argument", message: "family_id is required (multiple families with a Fidelity PlaidItem)", candidates: candidates.pluck(:id) }.to_json)
        exit 1
      end
    else
      family = Family.find_by(id: family_id)
      if family.nil?
        puts({ ok: false, error: "not_found", family_id: family_id }.to_json)
        exit 1
      end
    end

    snapshot_date = snap_str ? Date.parse(snap_str) : nil

    importer = FidelityExport::PositionsImporter.new(
      json_path: path,
      family: family,
      snapshot_date: snapshot_date,
      dry_run: dry_run,
      logger: Rails.logger
    )

    result = importer.call

    output = {
      ok: true,
      dry_run: dry_run,
      path: path,
      family_id: family.id,
      snapshot_date: importer.instance_variable_get(:@snapshot_date).to_s
    }.merge(result.to_h)

    puts JSON.pretty_generate(output)
  end
end
