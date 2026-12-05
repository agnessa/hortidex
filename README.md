# hortidex

A curated, versioned snapshot of plant taxonomy data derived from Plants of the World Online (WCVP), UPOV GENIE, and the EU Plant Variety Database, packaged as a Ruby gem: CSV data files plus an ActiveRecord-compatible apply task that upserts the dataset into a Postgres database.

Source, licence, and citation for each bundled dataset live in [`data/attribution.yml`](data/attribution.yml) — the single source of truth, so dataset descriptions don't drift across files.

## Requirements

- Ruby 3.3+
- PostgreSQL with the `ltree` extension
- ActiveRecord 7+

## Installation

Hortidex is distributed through GitHub, not RubyGems. Add it to your `Gemfile`
pinned to a release tag:

```ruby
gem "hortidex", github: "agnessa/hortidex", tag: "v2.3.0"
```

## Database setup

Generate the migration and run it:

```
bin/rails generate hortidex:install
bin/rails db:migrate
```

This creates three tables.

**`taxon_concepts`** — the main taxonomy table. Each row is a name record from the source datasets.

| Column             | Type     | Notes                                                                                                                                                            |
|--------------------|----------|------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `id`               | uuid     | Stable across versions within a MAJOR release                                                                                                                    |
| `rank`             | string   | `family`, `genus`, `species`, `subspecies`, `variety`, `subvariety`, `form`, `subform`, `cultivar`, `nothosubspecies`, `nothovariety`, `nothoform`, `convariety` |
| `source`           | string   | `powo`, `upov`, `eupvp`                                                                                                                                          |
| `status`           | string   | `accepted`, `synonym`, `orthographic`, `illegitimate`, `invalid`, `misapplied`                                                                                   |
| `scientific_name`  | string   | Full name including rank connector for infraspecific taxa                                                                                                        |
| `authorship`       | string   | May be nil for cultivars and some variety records                                                                                                                |
| `parent_id`        | uuid     | FK → `taxon_concepts`; nil for family-rank records                                                                                                               |
| `accepted_name_id` | uuid     | FK → `taxon_concepts`; nil for accepted taxa                                                                                                                     |
| `powo_id`          | string   | POWO plant identifier; unique where present                                                                                                                      |
| `upov_code`        | string   | UPOV code; present for taxa sourced from GENIE                                                                                                                   |
| `gbif_id`          | string   | GBIF taxon key; unique where present                                                                                                                             |
| `life_form`        | string   | Optional. POWO life form description, verbatim (e.g. `shrub or tree`); nil when POWO has none                                                                    |
| `acronym`          | string   | Optional. Weber-Kew three-letter family acronym (e.g. `ROS` for Rosaceae); family rows only, nil when the family has no published acronym                       |
| `ancestor_path`    | ltree    | Materialised path of `id` segments for ancestor/descendant queries                                                                                               |
| `search_vector`    | tsvector | Full-text index over `scientific_name`                                                                                                                           |
| `hortidex_version` | string   | Dataset release this row was last backed by an upstream source; carry-over rows keep an older value                                                              |

**`common_names`** — vernacular names, one row per name per locale per taxon.

| Column             | Type    | Notes                                             |
|--------------------|---------|---------------------------------------------------|
| `taxon_concept_id` | uuid    | FK → `taxon_concepts`                             |
| `locale`           | string  | BCP 47 language tag (`en`, `de`, `fr`, `es`)      |
| `name`             | string  | Common name                                       |
| `preferred`        | boolean | Whether this is the preferred name for the locale |
| `source`           | string  | Source dataset                                    |

**`taxonomy_apply_runs`** — internal bookkeeping for each `taxonomy:apply` run; no application code needs to read it directly.

| Column             | Type      | Notes                                                          |
|--------------------|-----------|----------------------------------------------------------------|
| `hortidex_version` | string    | Gem version the run applied                                    |
| `status`           | smallint  | `0` running, `1` succeeded, `2` failed                         |
| `started_at`       | timestamp | Stamped when the run begins (NOT NULL)                         |
| `completed_at`     | timestamp | Stamped only on success; NULL while running or after a failure |

A run is inserted as `running` with `started_at` *before* the apply transaction — so a crash still leaves a trace — then settled to `succeeded` (stamping `completed_at`) or `failed`. The downgrade guard reads the latest **succeeded** row and raises if the current gem is older than the last version successfully applied.

Both FKs on `taxon_concepts` are `DEFERRABLE DEFERRED` to allow the apply task to upsert rows without ordering constraints.

## Setup

Register any app tables that hold `taxon_concept_id` foreign keys in an initializer. The apply task uses this list to remap IDs during concordance steps:

```ruby
# config/initializers/hortidex.rb
Hortidex.configure do |config|
  config.taxon_reference_columns << {table: "trees",     column: "taxon_concept_id"}
  config.taxon_reference_columns << {table: "specimens", column: "taxon_concept_id"}
end
```

Optionally restrict which common-name locales are written to the database:

```ruby
config.locales = %w[en de fr]  # nil (default) imports all available locales
```

The Railtie registers the rake tasks automatically when used inside a Rails app.

## Usage

Apply the current gem version to the database:

```
bin/rails taxonomy:apply
```

`life_form` (added in 2.1.0) and `acronym` (added in 2.3.0) are optional. Installs created before them keep working, and `taxonomy:apply` prints a warning that the data was skipped. To receive it, add the column(s) and re-apply:

```ruby
add_column :taxon_concepts, :life_form, :string
add_column :taxon_concepts, :acronym, :string
```

### Example

What you get for sour cherry, *Prunus cerasus*, and its family, with the model concern ([below](#model-concern)) included. Values are from the 2.3.0 data; ids are shortened.

```ruby
cherry = TaxonConcept.find_by!(scientific_name: "Prunus cerasus", source: "powo")
cherry.rank         # => "species"
cherry.status       # => "accepted"
cherry.authorship   # => "L."
cherry.powo_id      # => "729574-1"
cherry.upov_code    # => "PRUNU_CSS"
cherry.life_form    # => "tree"
cherry.name_parts   # => [["Prunus cerasus", true]]

TaxonConcept.find(cherry.ancestor_path_ids).map { [_1.rank, _1.scientific_name] }
# => [["family", "Rosaceae"], ["genus", "Prunus"], ["species", "Prunus cerasus"]]

family = cherry.parent.parent
family.scientific_name  # => "Rosaceae"
family.acronym          # => "ROS"

cherry.common_names.where(locale: "en").pluck(:name).sort
# => ["Maraschino cherry", "dwarf cherry", "morello cherry", "pie cherry", "sour cherry", "tart cherry"]
cherry.common_names.where(locale: "de").pluck(:name).sort
# => ["Maraschino-Kirsche", "Sauerkirsche", "Sauerkirschenbaum", "Weichsel"]

cherry.children.count                  # => 331
cherry.children.distinct.pluck(:rank, :source)
# => [["cultivar", "eupvp"]]  registered EU PVP varieties, e.g. "Prunus cerasus 'Rheinländische Schattenmorelle'"
```

The same rows in `taxon_concepts`:

| id         | rank     | source | scientific_name   | authorship | parent_id  | powo_id    | upov_code   | life_form | acronym |
|------------|----------|--------|-------------------|------------|------------|------------|-------------|-----------|---------|
| `f0f4f4fc…` | family   | powo   | Rosaceae          |            |            |            |             |           | ROS     |
| `34401c40…` | genus    | powo   | Prunus            | L.         | `f0f4f4fc…` | 30003057-2 | PRUNU       |           |         |
| `c0a76097…` | species  | powo   | Prunus cerasus    | L.         | `34401c40…` | 729574-1   | PRUNU_CSS   | tree      |         |

## Versioning

| Bump      | When                                                                                  |
|-----------|---------------------------------------------------------------------------------------|
| **MAJOR** | UUID scheme or schema changes — requires concordance step, test against a clone first |
| **MINOR** | New dataset update or new source — safe upsert, no ID remapping                       |
| **PATCH** | Data corrections — authorship fixes, matching errors, wrong accepted name             |

A MAJOR bump means the concordance step is non-optional. Run `taxonomy:apply` against a database clone before applying to production.

## Data contract

`rank`, `source`, and `status` are stored as plain strings. New values introduced by future POWO releases arrive as new strings without requiring a gem update or code change in the consuming app.

Available constants for validation and display logic:

```ruby
Hortidex::RANKS               # => ["family", "genus", "species", ...]
Hortidex::SOURCES             # => ["powo", "upov", "eupvp"]
Hortidex::VALID_PARENT_RANKS  # => {"species" => ["genus"], ...}
Hortidex::RANK_CONNECTOR      # => {"subspecies" => "subsp.", "variety" => "var.", ...}
```

## Model concern

Include `Hortidex::TaxonConcept` in the app's model to get associations, scopes, predicate methods, and name formatting:

```ruby
class TaxonConcept < ApplicationRecord
  include Hortidex::TaxonConcept

  # App-specific additions:
  has_many :trees
end
```

The concern provides:

- `belongs_to :parent`, `has_many :children`
- `belongs_to :accepted_name`, `has_many :other_names`
- `has_many :common_names`
- `scope :accepted` — taxa with no `accepted_name_id` (the canonical records)
- `canonical` — returns self for canonical taxa; follows `accepted_name` for all others regardless of status
- `current?` — true when `accepted_name_id` is nil
- `family_rank?`, `genus_rank?`, `species_rank?` … predicate methods for each rank
- `powo_source?`, `upov_source?`, `eupvp_source?` … predicate methods for each source
- `name_parts` — see [Name formatting](#name-formatting) below

`canonical` is built around `accepted_name_id`, not status strings, so it works for all POWO status values (`synonym`, `orthographic`, `illegitimate`, `invalid`, `misapplied`) without changes.

## Name formatting

`taxon_concept.name_parts` returns an array of `[text, italic?]` pairs that describe how to render the scientific name following botanical nomenclature conventions:

- Family and genus names are fully italicised; a leading hybrid `×` stays roman.
- Species (binomial) names are italicised; the hybrid `×` stays roman and splits the name.
- Infraspecific names italicise the binomial prefix and the infraepithet separately, leaving the rank connector (`subsp.`, `var.`, `f.`, etc.) roman.

```ruby
tc.name_parts
# family:       [["Rosaceae", true]]
# genus:        [["Rosa", true]]
# hybrid genus: [["× ", false], ["Takasakiara", true]]
# species:      [["Rosa canina", true]]
# hybrid sp.:   [["Rosa", true], [" × ", false], ["hibernica", true]]
# subspecies:   [["Rosa canina", true], [" subsp. ", false], ["vosagiaca", true]]
```

For POWO-sourced names (`powo_id` present) the split is always applied. For names from other sources (UPOV, EU PVP) that may contain verbatim authorship strings within the name field, the formatter applies a conservative heuristic: if the segments around the rank connector do not look like a standard two-part binomial and a single-word infraepithet, it falls back to returning the whole name as a single italic segment rather than producing incorrect markup. Complex cross-hybrid names at infraspecific rank fall through further to a `×`-based split if one is present.

To render as HTML in a Rails view:

```ruby
safe_join(taxon_concept.name_parts.map { |text, italic|
  italic ? content_tag(:em, text) : text
})
```

`Hortidex::NameFormatter.parts(scientific_name, rank, trusted: false)` is also available as a standalone class method for callers that do not go through the model concern.

## Known gaps

`import_issues.csv.gz` is shipped with each gem version and lists taxa that could not be resolved during the import — unmatched UPOV entries, unresolvable parents, retired POWO IDs with no replacement found. These are known gaps, not failures. Inspect this file if a taxon you expect is absent from the dataset.

## Attribution

Licence and citation details for each upstream source (POWO/WCVP, UPOV GENIE, EU Plant Variety Portal, Weber-Kew family acronyms) are shipped with the gem and available as structured data via `Hortidex::Attribution`:

```ruby
Hortidex::Attribution.dataset.to_s     # "hortidex 2.3.0 (https://github.com/agnessa/hortidex)"
Hortidex::Attribution.dataset.to_html  # linked name and version, for a heading such as
                                       # "Plant data from hortidex 2.3.0, compiled from:"

Hortidex::Attribution.sources.each do |source|
  puts source.name           # "WCVP: World Checklist of Vascular Plants"
  puts source.rightsholder   # "Royal Botanic Gardens, Kew"
  puts source.license.name   # "CC BY 3.0"
  puts source.description
  puts source.citation.to_s  # plain-text citation, e.g. "Govaerts R (ed.) (2026). WCVP: ... Accessed 2026-06-04."
  puts source.citation.to_html
end

Hortidex::Attribution["powo"] # look up a single source by id
```

`dataset` describes hortidex itself (`name`, `url`, `version`), so a credits page can link it once above the sources. It declares no licence of its own: each part of the data stays under its source's licence.

`references` lists further works the data draws on beyond the main `citation` (empty when there are none), as the same structured citation objects, with `to_s` / `to_html`. Weber-Kew has no stated licence, so its `license.name` and `license.url` are nil.

Each `citation` is a structured object (`author`, `year`, `title`, `container`, `url`, `accessed_on`) so that consumers can lay the parts out themselves, or use the ready-made `to_s` / `to_html` renderings. This data is hand-maintained alongside each taxonomy update — see [data/attribution.yml](data/attribution.yml) — so the wording and access dates always match the data you received with this gem version.
