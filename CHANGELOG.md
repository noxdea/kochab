# Changelog

## Unreleased

- Leave no comma behind when a removed key is repeated at the end of an object.

## 0.2.2 — 2026-12-28

- Resolve JSON Schema references by URI: to an `$id` in the same schema, and to
  the schemas passed in `schemas:`. Every reference with a URI raised.
- Enforce `unevaluatedProperties` and `unevaluatedItems` in strict JSON Schemas,
  and follow `$dynamicRef` and `$recursiveRef`. They were ignored.
- Accept strict JSON Schemas whose root also accepts other values than an object,
  as those of Prettier and OpenAPI 3.1 do.
- Accept `"exclusiveMinimum": true`, `"id"`, and sizes such as `2.0`, which older
  JSON Schemas use.
- Match `.`, `\s`, and `\S` in JSON Schema patterns as ECMA-262 defines them, and
  show the pattern as it was written in diagnostics.
- Do not take an `$anchor` inside `enum`, `const`, `default`, or `examples` for a name.
- Enforce `dependentSchemas` and the older `dependencies` in strict JSON Schemas.
- Follow JSON Schema references to a name, given by `$anchor` or by an `$id` such as `#name`.

## 0.2.1 — 2026-12-24

- Fix recursive JSON Schemas: a definition referenced under several property
  names is validated under each of them, and `"$ref": "#"` no longer raises.
- Import JSON Schemas whose definitions refer to each other without expanding
  every path through them, which took factorial time.
- Parse faster by reading plain strings and numbers directly.
- Look up object members by key instead of scanning them, so validating wide
  objects takes time proportional to their size.
- Add `Document#set(path, value, create_parents: true)`, which adds the missing
  objects above a new member in the same edit.
- Add `Schema.from_json_schema(hash, strict: true)`, which also enforces `const`,
  `multipleOf`, `pattern`, `uniqueItems`, `contains`, `prefixItems`,
  `patternProperties`, `propertyNames`, `dependentRequired`, `allOf`, `anyOf`,
  `oneOf`, `not`, `if`/`then`/`else`, boolean schemas, and keywords beside `$ref`.

## 0.2.0 — 2026-09-15

- Add schema DSL, defaults, source-aware validation, and field metadata.
- Add safe layered merging that retains earlier values when later values are invalid.
- Add a JSON Schema subset importer.

## 0.1.0 — 2026-09-11

- Initial release.
