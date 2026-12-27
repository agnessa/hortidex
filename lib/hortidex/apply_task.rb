# frozen_string_literal: true

require "csv"
require "zlib"

module Hortidex
  class ApplyTask
    DATA_DIR = File.expand_path("../../data", __dir__)
    BATCH_SIZE = 500
    # taxon_concepts columns added after the original install migration (with the
    # release that added them); the data for any the install lacks is skipped.
    OPTIONAL_COLUMNS = %w[life_form acronym].freeze # 2.1.0, 2.3.0

    # A taxonomy_apply_runs row is created :running before the apply transaction
    # and settled to :succeeded (with completed_at) or :failed afterwards.
    RUN_STATUS = {running: 0, succeeded: 1, failed: 2}.freeze

    def initialize(data_dir: DATA_DIR)
      @data_dir = data_dir
    end

    def run
      conn = ActiveRecord::Base.connection
      check_version!(conn)

      # The run row lives outside the data transaction so a rollback still leaves a
      # durable record: created :running, then settled :succeeded / :failed.
      run_id = start_run(conn)
      begin
        conn.transaction do
          conn.execute("SET CONSTRAINTS ALL DEFERRED")
          apply_concordance(conn)
          upsert_taxon_concepts(conn)
          upsert_common_names(conn)
          refresh_search_vector(conn)
        end
      rescue
        settle_run(conn, run_id, RUN_STATUS[:failed])
        raise
      end
      settle_run(conn, run_id, RUN_STATUS[:succeeded])
    end

    private

    def check_version!(conn)
      # Only successful applies gate the guard; :running / :failed rows don't reflect
      # data that's actually in the table. started_at is NOT NULL, so the ordering is
      # unambiguous.
      last = conn.select_one(
        "SELECT hortidex_version FROM taxonomy_apply_runs " \
        "WHERE status = #{RUN_STATUS[:succeeded]} ORDER BY started_at DESC LIMIT 1"
      )
      return unless last

      last_ver = Gem::Version.new(last["hortidex_version"])
      this_ver = Gem::Version.new(Hortidex::VERSION)
      if this_ver < last_ver
        raise "Downgrade refused: current gem #{Hortidex::VERSION} < last applied #{last["hortidex_version"]}"
      end
    end

    def apply_concordance(conn)
      path = File.join(@data_dir, "concordance.csv.gz")
      rows = Zlib::GzipReader.open(path) { |gz| CSV.new(gz, headers: true).to_a }
      return if rows.empty?

      conn.execute("CREATE TEMP TABLE temp_concordance (old_uuid TEXT, new_uuid TEXT, reason TEXT)")

      rows.each_slice(BATCH_SIZE) do |slice|
        values = slice.map { |r| "(#{conn.quote(r["old_uuid"])}, #{conn.quote(r["new_uuid"])}, #{conn.quote(r["reason"])})" }.join(", ")
        conn.execute("INSERT INTO temp_concordance VALUES #{values}")
      end

      # Taxa about to be merged may each have a preferred name for the same locale.
      # Keep the surviving taxon's, so apps can enforce one per taxon and locale.
      conn.execute(<<~SQL)
        UPDATE common_names SET preferred = false
        WHERE id IN (
          SELECT id FROM (
            SELECT cn.id, ROW_NUMBER() OVER (
              PARTITION BY COALESCE(c.new_uuid::uuid, cn.taxon_concept_id), cn.locale
              ORDER BY c.new_uuid IS NOT NULL, cn.id
            ) AS position
            FROM common_names cn
            LEFT JOIN temp_concordance c ON c.old_uuid::uuid = cn.taxon_concept_id
            WHERE cn.preferred
          ) ranked
          WHERE position > 1
        )
      SQL

      # Remap built-in FK columns before touching the primary key.
      [
        ["taxon_concepts", "parent_id"],
        ["taxon_concepts", "accepted_name_id"],
        ["common_names", "taxon_concept_id"]
      ].each do |table, column|
        conn.execute(<<~SQL)
          UPDATE #{table} SET #{column} = c.new_uuid::uuid
          FROM temp_concordance c WHERE #{table}.#{column} = c.old_uuid::uuid
        SQL
      end

      # Remap client-registered tables.
      Hortidex.configuration.taxon_reference_columns.each do |entry|
        conn.execute(<<~SQL)
          UPDATE #{entry[:table]} SET #{entry[:column]} = c.new_uuid::uuid
          FROM temp_concordance c WHERE #{entry[:table]}.#{entry[:column]} = c.old_uuid::uuid
        SQL
      end

      # Remap the primary key last. Two cases:
      #   * rename — the new id doesn't exist yet → move the row's id over.
      #   * merge  — the new id already exists (e.g. powo_adoption); the FK
      #     columns above already point at it, so drop the redundant old row.
      conn.execute(<<~SQL)
        UPDATE taxon_concepts t SET id = c.new_uuid::uuid
        FROM temp_concordance c
        WHERE t.id = c.old_uuid::uuid
          AND NOT EXISTS (SELECT 1 FROM taxon_concepts e WHERE e.id = c.new_uuid::uuid)
      SQL

      conn.execute(<<~SQL)
        DELETE FROM taxon_concepts t
        USING temp_concordance c
        WHERE t.id = c.old_uuid::uuid
          AND EXISTS (SELECT 1 FROM taxon_concepts e WHERE e.id = c.new_uuid::uuid)
      SQL

      conn.execute("DROP TABLE temp_concordance")
    end

    def upsert_taxon_concepts(conn)
      path = File.join(@data_dir, "taxon_concepts.csv.gz")

      conn.execute(<<~SQL)
        CREATE TEMP TABLE temp_taxon_concepts (
          id TEXT, rank TEXT, source TEXT, status TEXT,
          scientific_name TEXT, authorship TEXT,
          parent_id TEXT, accepted_name_id TEXT,
          ancestor_path TEXT, powo_id TEXT, upov_code TEXT, gbif_id TEXT,
          hortidex_version TEXT, life_form TEXT, acronym TEXT
        )
      SQL

      Zlib::GzipReader.open(path) do |gz|
        CSV.new(gz, headers: true).each_slice(BATCH_SIZE) do |slice|
          values = slice.map { |r| row_values(conn, r, %w[id rank source status scientific_name authorship parent_id accepted_name_id ancestor_path powo_id upov_code gbif_id hortidex_version life_form acronym]) }.join(", ")
          conn.execute("INSERT INTO temp_taxon_concepts VALUES #{values}")
        end
      end

      # Optional columns: installs that predate them keep working without a migration.
      optional, missing = OPTIONAL_COLUMNS.partition { |c| conn.column_exists?(:taxon_concepts, c) }
      missing.each { |c| warn "[hortidex] taxon_concepts has no #{c} column — #{c} data was not applied" }

      # hortidex_version is per-row provenance shipped in the data file (the release
      # each row was last backed by an upstream source), not the running gem version.
      upsert_sql = <<~SQL
        INSERT INTO taxon_concepts
          (id, rank, source, status, scientific_name, authorship,
           parent_id, accepted_name_id, ancestor_path, powo_id, upov_code, gbif_id,
           hortidex_version#{optional.map { |c| ", #{c}" }.join})
        SELECT id::uuid, rank, source, status, scientific_name, authorship,
               parent_id::uuid, accepted_name_id::uuid, ancestor_path::ltree, powo_id, upov_code, gbif_id,
               hortidex_version#{optional.map { |c| ", #{c}" }.join}
        FROM temp_taxon_concepts
        WHERE %{filter}
        ORDER BY COALESCE(LENGTH(ancestor_path) - LENGTH(REPLACE(ancestor_path, '.', '')), 0) ASC
        ON CONFLICT (id) DO UPDATE SET
          rank             = excluded.rank,
          source           = excluded.source,
          status           = excluded.status,
          scientific_name  = excluded.scientific_name,
          authorship       = excluded.authorship,
          parent_id        = excluded.parent_id,
          accepted_name_id = excluded.accepted_name_id,
          ancestor_path    = excluded.ancestor_path,
          upov_code        = excluded.upov_code,
          hortidex_version = excluded.hortidex_version
          #{optional.map { |c| ", #{c} = excluded.#{c}" }.join}
      SQL
      # Accepted taxa first (no accepted_name_id self-reference to satisfy), ordered
      # shallowest-first so parent rows exist before their children.
      # Synonyms second — all accepted targets are already present.
      conn.execute(upsert_sql % {filter: "accepted_name_id IS NULL"})
      conn.execute(upsert_sql % {filter: "accepted_name_id IS NOT NULL"})

      conn.execute("DROP TABLE temp_taxon_concepts")
    end

    def upsert_common_names(conn)
      paths = locale_files
      return if paths.empty?

      conn.execute(<<~SQL)
        CREATE TEMP TABLE temp_common_names
          (id TEXT, taxon_concept_id TEXT, locale TEXT, name TEXT, source TEXT, preferred TEXT)
      SQL

      paths.each do |path|
        Zlib::GzipReader.open(path) do |gz|
          CSV.new(gz, headers: true).each_slice(BATCH_SIZE) do |slice|
            values = slice.map { |r| row_values(conn, r, %w[id taxon_concept_id locale name source preferred]) }.join(", ")
            conn.execute("INSERT INTO temp_common_names VALUES #{values}")
          end
        end
      end

      # Clear old preferred names wherever this release prefers a different one. Names
      # dropped from the dataset are never deleted, so they are covered here too.
      conn.execute(<<~SQL)
        UPDATE common_names cn SET preferred = false
        FROM temp_common_names t
        WHERE cn.preferred AND t.preferred::boolean
          AND cn.taxon_concept_id = t.taxon_concept_id::uuid
          AND cn.locale = t.locale
          AND cn.id <> t.id::uuid
      SQL

      conn.execute(<<~SQL)
        INSERT INTO common_names (id, taxon_concept_id, locale, name, source, preferred)
        SELECT id::uuid, taxon_concept_id::uuid, locale, name, source, preferred::boolean
        FROM temp_common_names
        ON CONFLICT (id) DO UPDATE SET
          taxon_concept_id = excluded.taxon_concept_id,
          name      = excluded.name,
          locale    = excluded.locale,
          source    = excluded.source,
          preferred = excluded.preferred
      SQL

      conn.execute("DROP TABLE temp_common_names")
    end

    # The upserts bypass the model callbacks that normally keep this up to date.
    def refresh_search_vector(conn)
      return unless conn.column_exists?(:taxon_concepts, :search_vector)

      vector = TaxonConcept.search_vector_sql("taxon_concepts")
      conn.execute(<<~SQL)
        UPDATE taxon_concepts SET search_vector = #{vector}
        WHERE search_vector IS DISTINCT FROM #{vector}
      SQL
    end

    def start_run(conn)
      conn.select_value(
        "INSERT INTO taxonomy_apply_runs (hortidex_version, status, started_at) " \
        "VALUES (#{conn.quote(Hortidex::VERSION)}, #{RUN_STATUS[:running]}, NOW()) " \
        "RETURNING id"
      )
    end

    def settle_run(conn, run_id, status)
      completed_at = (status == RUN_STATUS[:succeeded]) ? "NOW()" : "NULL"
      conn.execute(
        "UPDATE taxonomy_apply_runs SET status = #{status}, completed_at = #{completed_at} " \
        "WHERE id = #{conn.quote(run_id)}"
      )
    end

    def locale_files
      locales = Hortidex.configuration.locales
      all_files = Dir[File.join(@data_dir, "common_names_*.csv.gz")].sort

      if locales
        skipped = all_files.reject { |f| locales.include?(locale_from_path(f)) }
        skipped.each do |f|
          warn "[hortidex] locale '#{locale_from_path(f)}' is available in the gem but not configured — " \
               "existing rows in common_names for this locale were not updated"
        end
        all_files.select { |f| locales.include?(locale_from_path(f)) }
      else
        all_files
      end
    end

    def locale_from_path(path)
      File.basename(path, ".csv.gz").delete_prefix("common_names_")
    end

    def row_values(conn, row, columns)
      vals = columns.map { |c| conn.quote(row[c].presence) }
      "(#{vals.join(", ")})"
    end
  end
end
