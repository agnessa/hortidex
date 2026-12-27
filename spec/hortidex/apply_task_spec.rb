# frozen_string_literal: true

require "spec_helper"
require "csv"
require "fileutils"
require "securerandom"
require "tmpdir"
require "zlib"

TC_HEADERS = %w[id rank source status scientific_name authorship
  parent_id accepted_name_id ancestor_path powo_id upov_code gbif_id hortidex_version].freeze
CN_HEADERS = %w[id taxon_concept_id locale name source preferred].freeze
CO_HEADERS = %w[old_uuid new_uuid reason version].freeze

RSpec.describe Hortidex::ApplyTask do
  def gz_csv(path, headers, rows = [])
    Zlib::GzipWriter.open(path) do |gz|
      csv = CSV.new(gz)
      csv << headers
      rows.each { |r| csv << r }
    end
  end

  before(:all) do
    conn = ActiveRecord::Base.connection
    conn.execute(<<~SQL)
      CREATE TABLE taxon_concepts (
        id uuid PRIMARY KEY,
        rank text, source text, status text,
        scientific_name text, authorship text,
        parent_id uuid, accepted_name_id uuid,
        ancestor_path ltree,
        powo_id text, upov_code text, gbif_id text,
        hortidex_version text, life_form text, acronym text,
        search_vector tsvector
      )
    SQL
    conn.execute(<<~SQL)
      CREATE TABLE common_names (
        id uuid PRIMARY KEY,
        taxon_concept_id uuid,
        locale text, name text, source text, preferred boolean
      )
    SQL
    # Consumers may enforce this themselves, so the apply must never break it.
    conn.execute(<<~SQL)
      CREATE UNIQUE INDEX one_preferred_per_locale ON common_names (taxon_concept_id, locale) WHERE preferred
    SQL
    conn.execute(<<~SQL)
      CREATE TABLE taxonomy_apply_runs (
        id bigserial PRIMARY KEY,
        started_at timestamp NOT NULL,
        completed_at timestamp,
        status smallint NOT NULL DEFAULT 0,
        hortidex_version text NOT NULL
      )
    SQL
  end

  after(:all) do
    ActiveRecord::Base.connection.execute(
      "DROP TABLE IF EXISTS taxon_concepts, common_names, taxonomy_apply_runs CASCADE"
    )
  end

  let(:conn) { ActiveRecord::Base.connection }
  let(:data_dir) { Dir.mktmpdir("hortidex_spec") }

  after do
    FileUtils.rm_rf(data_dir)
    conn.execute("TRUNCATE taxon_concepts, common_names, taxonomy_apply_runs RESTART IDENTITY CASCADE")
  end

  def task
    Hortidex::ApplyTask.new(data_dir: data_dir)
  end

  def empty_concordance
    gz_csv(File.join(data_dir, "concordance.csv.gz"), CO_HEADERS)
  end

  describe "basic upsert" do
    let(:id) { SecureRandom.uuid }

    before do
      empty_concordance
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS,
        [[id, "family", "powo", "accepted", "Rosaceae", "Juss.",
          nil, nil, nil, nil, nil, nil, "2.0.0"]])
    end

    it "inserts taxon concepts into the database" do
      task.run
      row = conn.select_one("SELECT scientific_name FROM taxon_concepts WHERE id = #{conn.quote(id)}::uuid")
      expect(row["scientific_name"]).to eq("Rosaceae")
    end

    it "stamps hortidex_version per row from the data file, not the running gem version" do
      carried = SecureRandom.uuid
      # A carry-over row whose source backing froze in an earlier release.
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS,
        [[carried, "species", "eupvp", "accepted", "Rosa vetus", nil,
          nil, nil, nil, nil, nil, nil, "1.0.0"]])
      task.run
      row = conn.select_one("SELECT hortidex_version FROM taxon_concepts WHERE id = #{conn.quote(carried)}::uuid")
      expect(row["hortidex_version"]).to eq("1.0.0")
    end

    it "records the run in taxonomy_apply_runs" do
      task.run
      row = conn.select_one("SELECT hortidex_version FROM taxonomy_apply_runs ORDER BY started_at DESC LIMIT 1")
      expect(row["hortidex_version"]).to eq(Hortidex::VERSION)
    end

    it "inserts accepted taxa before synonyms (no FK violation in sequence)" do
      accepted_id = SecureRandom.uuid
      synonym_id = SecureRandom.uuid
      # synonym appears before its accepted target in the CSV — task must reorder
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS, [
        [synonym_id, "species", "powo", "synonym", "Rosa vulgaris", "Mill.", nil, accepted_id, nil, nil, nil, nil, "2.0.0"],
        [accepted_id, "species", "powo", "accepted", "Rosa canina", "L.", id, nil, nil, nil, nil, nil, "2.0.0"]
      ])
      expect { task.run }.not_to raise_error
      expect(conn.select_value("SELECT COUNT(*) FROM taxon_concepts").to_i).to eq(2)
    end
  end

  describe "optional columns" do
    let(:id) { SecureRandom.uuid }

    before do
      empty_concordance
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS + %w[life_form acronym],
        [[id, "family", "powo", "accepted", "Rosaceae", "Juss.",
          nil, nil, nil, nil, nil, nil, "2.3.0", "shrub", "ROS"]])
    end

    it "applies life_form and acronym, including over an existing row" do
      task.run
      conn.execute("UPDATE taxon_concepts SET life_form = 'stale', acronym = 'OLD'")
      task.run
      expect(conn.select_rows("SELECT life_form, acronym FROM taxon_concepts")).to eq([%w[shrub ROS]])
    end

    %w[life_form acronym].each do |column|
      context "when the install has no #{column} column" do
        before { conn.execute("ALTER TABLE taxon_concepts DROP COLUMN #{column}") }
        after { conn.execute("ALTER TABLE taxon_concepts ADD COLUMN #{column} text") }

        it "applies the rest of the row and warns" do
          expect { task.run }.to output(/no #{column} column/).to_stderr
          expect(conn.select_value("SELECT scientific_name FROM taxon_concepts")).to eq("Rosaceae")
        end
      end
    end
  end

  describe "concordance remapping" do
    let(:old_id) { SecureRandom.uuid }
    let(:new_id) { SecureRandom.uuid }

    before do
      conn.execute(<<~SQL)
        INSERT INTO taxon_concepts (id, rank, source, status, scientific_name, authorship, hortidex_version)
        VALUES ('#{old_id}'::uuid, 'family', 'powo', 'accepted', 'Rosaceae', 'Juss.', '#{Hortidex::VERSION}')
      SQL
      gz_csv(File.join(data_dir, "concordance.csv.gz"), CO_HEADERS,
        [[old_id, new_id, "merge", "2.0.0"]])
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS)
    end

    it "remaps the primary key from old_uuid to new_uuid" do
      task.run
      expect(conn.select_value("SELECT COUNT(*) FROM taxon_concepts WHERE id = '#{new_id}'::uuid").to_i).to eq(1)
      expect(conn.select_value("SELECT COUNT(*) FROM taxon_concepts WHERE id = '#{old_id}'::uuid").to_i).to eq(0)
    end

    context "when new_uuid already exists (merge, e.g. powo_adoption)" do
      before do
        # The redirect target is an accepted concept already in the table, so the
        # old row cannot simply be renamed onto it without a primary-key collision.
        conn.execute(<<~SQL)
          INSERT INTO taxon_concepts (id, rank, source, status, scientific_name, authorship, hortidex_version)
          VALUES ('#{new_id}'::uuid, 'genus', 'powo', 'accepted', 'Argyranthemum', 'Webb ex Sch.Bip.', '#{Hortidex::VERSION}')
        SQL
      end

      it "drops the redundant old row instead of colliding on the primary key" do
        expect { task.run }.not_to raise_error
        expect(conn.select_value("SELECT COUNT(*) FROM taxon_concepts WHERE id = '#{old_id}'::uuid").to_i).to eq(0)
        expect(conn.select_value("SELECT COUNT(*) FROM taxon_concepts WHERE id = '#{new_id}'::uuid").to_i).to eq(1)
      end

      it "repoints references off the merged-away row onto the surviving target" do
        child = SecureRandom.uuid
        cn = SecureRandom.uuid
        conn.execute(<<~SQL)
          INSERT INTO taxon_concepts (id, rank, source, status, scientific_name, authorship, parent_id, hortidex_version)
          VALUES ('#{child}'::uuid, 'species', 'powo', 'accepted', 'Argyranthemum frutescens', 'L.', '#{old_id}'::uuid, '#{Hortidex::VERSION}')
        SQL
        conn.execute(<<~SQL)
          INSERT INTO common_names (id, taxon_concept_id, locale, name, source, preferred)
          VALUES ('#{cn}'::uuid, '#{old_id}'::uuid, 'en', 'Marguerite', 'powo', true)
        SQL
        task.run
        expect(conn.select_value("SELECT parent_id FROM taxon_concepts WHERE id = '#{child}'::uuid")).to eq(new_id)
        expect(conn.select_value("SELECT taxon_concept_id FROM common_names WHERE id = '#{cn}'::uuid")).to eq(new_id)
      end

      it "keeps the surviving taxon's preferred name when both had one" do
        conn.execute(<<~SQL)
          INSERT INTO common_names (id, taxon_concept_id, locale, name, preferred) VALUES
            (gen_random_uuid(), '#{old_id}'::uuid, 'en', 'Old', true),
            (gen_random_uuid(), '#{new_id}'::uuid, 'en', 'Survivor', true)
        SQL
        task.run
        expect(conn.select_values("SELECT name FROM common_names WHERE preferred")).to eq(["Survivor"])
        expect(conn.select_value("SELECT COUNT(*) FROM common_names").to_i).to eq(2)
      end
    end
  end

  describe "version check" do
    before do
      conn.execute("INSERT INTO taxonomy_apply_runs (hortidex_version, status, started_at) VALUES ('999.0.0', 1, NOW())")
      empty_concordance
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS)
    end

    it "raises when the gem is older than the last succeeded version" do
      expect { task.run }.to raise_error(RuntimeError, /Downgrade refused/)
    end

    it "ignores non-succeeded runs when finding the last applied version" do
      # A newer version that only ever reached :running or :failed is not actually
      # in the table, so it must not gate the downgrade guard.
      conn.execute("UPDATE taxonomy_apply_runs SET status = 2 WHERE hortidex_version = '999.0.0'")
      expect { task.run }.not_to raise_error
    end
  end

  describe "run lifecycle" do
    let(:id) { SecureRandom.uuid }

    before do
      empty_concordance
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS,
        [[id, "family", "powo", "accepted", "Rosaceae", "Juss.", nil, nil, nil, nil, nil, nil, "2.0.0"]])
    end

    def last_run
      conn.select_one("SELECT status, started_at, completed_at FROM taxonomy_apply_runs ORDER BY started_at DESC LIMIT 1")
    end

    it "records a succeeded run, stamping started_at and completed_at" do
      task.run
      row = last_run
      expect(row["status"].to_i).to eq(1)
      expect(row["started_at"]).not_to be_nil
      expect(row["completed_at"]).not_to be_nil
    end

    it "marks the run failed (no completed_at) and re-raises when the apply blows up" do
      # A malformed id forces a cast error inside the apply transaction.
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS,
        [["not-a-uuid", "family", "powo", "accepted", "Rosaceae", "Juss.", nil, nil, nil, nil, nil, nil, "2.0.0"]])
      expect { task.run }.to raise_error(ActiveRecord::StatementInvalid)
      row = last_run
      expect(row["status"].to_i).to eq(2)
      expect(row["started_at"]).not_to be_nil
      expect(row["completed_at"]).to be_nil
    end
  end

  describe "common names" do
    let(:tc_id) { SecureRandom.uuid }
    let(:cn_id) { SecureRandom.uuid }

    before do
      empty_concordance
      gz_csv(File.join(data_dir, "taxon_concepts.csv.gz"), TC_HEADERS,
        [[tc_id, "family", "powo", "accepted", "Rosaceae", "Juss.", nil, nil, nil, nil, nil, nil, "2.0.0"]])
      gz_csv(File.join(data_dir, "common_names_en.csv.gz"), CN_HEADERS,
        [[cn_id, tc_id, "en", "Rose family", "powo", "true"]])
    end

    it "inserts common names for configured locales" do
      task.run
      row = conn.select_one("SELECT name FROM common_names WHERE id = #{conn.quote(cn_id)}::uuid")
      expect(row["name"]).to eq("Rose family")
    end

    it "clears the old preferred name when another one becomes preferred" do
      task.run
      gz_csv(File.join(data_dir, "common_names_en.csv.gz"), CN_HEADERS,
        [[SecureRandom.uuid, tc_id, "en", "Roses", "powo", "1"], [cn_id, tc_id, "en", "Rose family", "powo", "0"]])
      task.run
      expect(conn.select_values("SELECT name FROM common_names WHERE preferred")).to eq(["Roses"])
    end

    it "clears a preferred name that is no longer shipped, leaving other taxa and locales alone" do
      other_tc = SecureRandom.uuid
      conn.execute(<<~SQL)
        INSERT INTO common_names (id, taxon_concept_id, locale, name, preferred) VALUES
          (gen_random_uuid(), '#{tc_id}'::uuid, 'en', 'Dropped', true),
          (gen_random_uuid(), '#{tc_id}'::uuid, 'pl', 'Różowate', true),
          (gen_random_uuid(), '#{other_tc}'::uuid, 'en', 'Custom', true)
      SQL
      task.run
      expect(conn.select_values("SELECT name FROM common_names WHERE preferred"))
        .to contain_exactly("Rose family", "Różowate", "Custom")
    end

    it "moves a name to its new taxon" do
      task.run
      moved_to = SecureRandom.uuid
      gz_csv(File.join(data_dir, "common_names_en.csv.gz"), CN_HEADERS,
        [[SecureRandom.uuid, tc_id, "en", "Roses", "powo", "1"], [cn_id, moved_to, "en", "Rose family", "powo", "1"]])
      task.run
      expect(conn.select_value("SELECT taxon_concept_id FROM common_names WHERE id = '#{cn_id}'::uuid")).to eq(moved_to)
    end

    def matches(term)
      conn.select_values("SELECT id FROM taxon_concepts WHERE search_vector @@ to_tsquery('simple', '#{term}')")
    end

    it "makes taxa searchable by scientific name and common name" do
      task.run
      expect(matches("rosaceae")).to eq([tc_id])
      expect(matches("family")).to eq([tc_id])
    end

    it "refreshes the search index when a name changes" do
      task.run
      gz_csv(File.join(data_dir, "common_names_en.csv.gz"), CN_HEADERS, [[cn_id, tc_id, "en", "Rosids", "powo", "1"]])
      task.run
      expect(matches("rosids")).to eq([tc_id])
      expect(matches("family")).to be_empty
    end

    it "still applies when the app has no search_vector column" do
      conn.execute("ALTER TABLE taxon_concepts DROP COLUMN search_vector")
      expect { task.run }.not_to raise_error
    ensure
      conn.execute("ALTER TABLE taxon_concepts ADD COLUMN search_vector tsvector")
    end

    it "emits a warning for locale files not in config.locales" do
      gz_csv(File.join(data_dir, "common_names_fr.csv.gz"), CN_HEADERS)
      Hortidex.configuration.locales = %w[en]
      expect { task.run }.to output(/locale 'fr' is available/).to_stderr
    ensure
      Hortidex.configuration.locales = nil
    end
  end
end
