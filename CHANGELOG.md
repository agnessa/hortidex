# Changelog

All notable changes to this project will be documented in this file.

## [2.5.0] — 2026-12-28

Adds Wikidata common names (en, es, fr, de, pl, pt) on the same data snapshot as 2.1.0. No ids changed <and no concordance entries were added.

- `taxonomy:apply` now keeps at most one preferred common name per taxon and locale:
  it clears the old one when a release prefers a different name, or when two taxa are
  merged. Previously this failed in apps with a unique index on preferred names.
- `taxonomy:apply` now moves an existing common name when its taxon changes.
- `taxonomy:apply` now refreshes `search_vector`, so new names are searchable without
  running `TaxonConcept.reindex` afterwards.

## [2.4.0] — 2026-12-27

Code-only release: the bundled data is the same snapshot as 2.3.0.

- Require Ruby 3.4 or newer (drop Ruby 3.3). Tested on Ruby 3.4, 4.0 and 4.1.
- Load `cgi/escape` instead of `cgi`, which Ruby 4.0+ removed (it now prints a
  warning when required).

## [2.3.0] — 2026-12-05

Adds Weber-Kew family acronyms on the same data snapshot as 2.1.0. No ids changed
and no concordance entries were added, so this applies as a straight upsert.

- Add an optional `taxon_concepts.acronym` column: the Weber-Kew three-letter family
  acronym (e.g. `ROS` for Rosaceae), on family rows only. 449 of the 457 published
  families have one; the rest have no published acronym and stay nil. New installs
  get it from the install migration. Existing installs keep working without it, and
  `taxonomy:apply` warns that the data was skipped; to receive it, run
  `add_column :taxon_concepts, :acronym, :string` and re-apply.
- Add a `weber_kew` source to `data/attribution.yml`, and `Attribution::Source#references`:
  further works the data draws on beyond the main citation (for Weber-Kew, Weber 1982
  and Nickrent 2010), as `Citation` records with `to_s` / `to_html`.
- Add `Hortidex::Attribution.dataset`: hortidex itself (name, repo url, gem version)
  with `to_s` / `to_html`, so a credits page can link it once above the sources.

## [2.2.0] — 2026-11-22

Code-only release: the bundled data is the same snapshot as 2.1.0.

- Add `TaxonConcept#ancestor_path_ids`: the ids in `ancestor_path`, root first and
  ending with the taxon's own id, with the hyphens that `reindex_ancestor_path`
  swaps to underscores for ltree restored. Saves consumers from decoding the path
  themselves.

## [2.1.0] — 2026-11-08

Refreshed UPOV GENIE and EU Plant Variety Portal data (both 2026-11-08) on the same
WCVP snapshot as 2.0.0, plus POWO life form. No ids changed and no concordance
entries were added, so this applies as a straight upsert.

- Add an optional `taxon_concepts.life_form` column: POWO's life form description,
  verbatim (e.g. `shrub or tree`). New installs get it from the install migration.
  Existing installs keep working without it, and `taxonomy:apply` warns that the data
  was skipped; to receive it, run `add_column :taxon_concepts, :life_form, :string`
  and re-apply.
- 9,722 new published taxa, including 9,695 new EU PVP cultivars and 64 new UPOV codes.
- Correct 31 UPOV names, mostly "Hybrids between …" entries whose genera had been
  dropped by name parsing (e.g. `Hybrids between reticulata sinensis`).
- Refresh 4,994 cultivar names to match their parent taxon's current name. Most are
  beets, e.g. `Beta vulgaris Sugar Beet Group 'X'` is now
  `Beta vulgaris var. altissima 'X'`. Their ids are unchanged.

## [2.0.1] — 2026-07-04

Maintenance release: packaging cleanup, an attribution correction, and a data
regeneration from the same upstream snapshot as 2.0.0. Taxonomy counts and ids are
unchanged, so this applies as a straight upsert with no concordance step.

- Slim the published gem to its runtime payload — library code, the bundled data
  files, the rake task, and the root docs. Dev-only files (`.github/`, `.gitignore`,
  `.standard.yml`) are no longer shipped, and `homepage` metadata is now set.
- Correct the EU Plant Variety Portal licence URL in `attribution.yml` to point to
  the CC BY 4.0 deed (it previously linked the European Commission legal-notice
  page), and tighten the EU PVP modifications wording.
- Normalise casing in `import_issues.csv.gz`: the `source` column is now lowercase
  (`powo`/`upov`/`eupvp`) to match `taxon_concepts.source`, and `source_status` now
  consistently carries the verbatim upstream Title Case.

## [2.0.0] — 2026-06-22

Refreshed dataset from new upstream snapshots (WCVP 2026-06-04, UPOV GENIE 2026-06-12,
EU Plant Variety Portal 2026-06-12).

This is a MAJOR release: some `taxon_concepts` ids changed as upstream reclassified,
retired, or merged taxa. The bundled `concordance.csv.gz` now carries 166 redirects
(old uuid → new uuid) and `taxonomy:apply` automatically remaps both built-in and
client-registered foreign keys, so following an old id lands on its successor.

- Updated POWO/WCVP, UPOV, and EU PVP data to the June 2026 snapshots
- Ship `concordance.csv.gz` redirects for ids changed/retired/merged since 1.0.0
  (`powo_id_change`, `powo_adoption`, `powo_retirement`, `powo_reclassified`,
  `powo_autonym_to_parent`, `powo_synonym_to_accepted`, `powo_typo_fix`, `upov_remap`)
- Families now ship only as ancestors of published taxa; emptied "phantom" families
  are retired (redirected to the surviving family or dropped)
- Bundle `dataset_info.yml` — a summary/provenance card for the snapshot
- `taxon_concepts.hortidex_version` now carries per-row provenance — the release each
  row was last backed by an upstream source — instead of the running gem version.
  Carry-over rows (shipped but no longer in the current source) keep an older value;
  the gem version that performed an apply is still recorded in `taxonomy_apply_runs`
- Add `Hortidex::Attribution` — structured licence and citation records for each upstream
  source (POWO/WCVP, UPOV GENIE, EU PVP), loaded from the bundled `attribution.yml`, with
  `to_s` / `to_html` citation renderings so the wording and access dates always match the
  shipped data

## [1.0.0] — 2026-05-22

Initial release.

- POWO/WCVP accepted names, synonyms, and full taxonomic hierarchy from family to infraspecific rank
- UPOV GENIE codes for genera, species, and infraspecific taxa
- EU Plant Variety Database registered variety denominations
- `Hortidex::TaxonConcept` concern — associations, scopes, predicate methods, `name_parts`
- `Hortidex::NameFormatter` — botanical name decomposition for display (italic/roman segments)
- `taxonomy:apply` rake task — upserts dataset into Postgres using ltree and tsvector
- Rails generator (`hortidex:install`) for migration and initializer
