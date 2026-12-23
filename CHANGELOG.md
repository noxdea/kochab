# Changelog

## Unreleased

- Fix recursive JSON Schemas: a definition referenced under several property
  names is validated under each of them, and `"$ref": "#"` no longer raises.
- Parse faster by reading plain strings and numbers directly.

## 0.2.0 — 2026-09-15

- Add schema DSL, defaults, source-aware validation, and field metadata.
- Add safe layered merging that retains earlier values when later values are invalid.
- Add a JSON Schema subset importer.

## 0.1.0 — 2026-09-11

- Initial release.
