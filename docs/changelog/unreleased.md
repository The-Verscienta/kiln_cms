# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="search-floor-nearest-chunk"></a>

- **A judged any-term hit is measured by its nearest section, whichever legs returned it (#3646).** With `:keyword_any` (or `:fuzzy`) in `semantic_floor_legs`, the relevance floor reads a lexical hit's nearest block and chunk distances so a long document whose matching passage sits past the embedding window is not judged by its head alone (#1936). It did that only for a hit no semantic leg returned. A hit the document leg also returned was judged by its head distance plus whatever the block leg kept in its top 50 documents, so a page with a far head and a near late chunk was dropped whenever 50 other documents' sections sat nearer the query.
  - `judged_distances/2` in `KilnCMS.Search` now reads block and chunk distances for every judged lexical hit; the document's own distance is still read only for a hit no semantic leg measured.
  - Cost: one read per grain (blocks, chunks) on the document-id index, filtered to the judged lexical hits, timed in the section's `:fuse`. With the default floor legs every judged hit is semantic-only and nothing extra runs.
  - No migration, config or API change.
