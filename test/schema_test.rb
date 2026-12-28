# frozen_string_literal: true

require_relative "test_helper"

class SchemaTest < Minitest::Test
  def setup
    @schema = Kochab::Schema.define do
      boolean "format_on_save", default: false, description: "Format on save"
      integer "font_size", default: 14, minimum: 6, maximum: 96
      enum "theme", values: %w[auto light dark], default: "auto"
      object "minimap" do
        boolean "enabled", default: false
        integer "width", default: 100, minimum: 20, maximum: 400
      end
      array "code_actions_on_save", items: :string, default: []
      map "languages", value: ->(schema) { schema.integer "tab_size", default: 2, minimum: 1 }
    end
  end

  def test_dsl_builds_defaults_and_metadata
    assert_equal({
      "format_on_save" => false,
      "font_size" => 14,
      "theme" => "auto",
      "minimap" => {"enabled" => false, "width" => 100},
      "code_actions_on_save" => []
    }, @schema.defaults)

    @schema.defaults["minimap"]["width"] = 1
    assert_equal 100, @schema.defaults.dig("minimap", "width")
    assert_equal :integer, @schema.describe(["minimap", "width"]).type
    assert_equal :integer, @schema.describe(["languages", "ruby", "tab_size"]).type
    assert_equal %w[auto light dark], @schema.describe(["theme"]).enum
    assert_includes @schema.fields.map(&:path), ["languages", "*", "tab_size"]
    assert_nil @schema.describe(["missing"])
  end

  def test_validate_reports_value_ranges_for_each_constraint
    text = <<~JSONC
      {
        "format_on_save": "yes",
        "font_size": 4,
        "theme": "blue",
        "minimap": {"width": 500},
        "code_actions_on_save": ["fix", 1],
        "languages": {"ruby": {"tab_size": 0}}
      }
    JSONC
    document = Kochab.parse(text)
    diagnostics = @schema.validate(document)

    expected_paths = [["format_on_save"], ["font_size"], ["theme"], ["minimap", "width"],
      ["code_actions_on_save", 1], ["languages", "ruby", "tab_size"]]
    assert_equal expected_paths, diagnostics.map(&:path)
    diagnostics.each do |diagnostic|
      assert_equal document.range_of(diagnostic.path), diagnostic.range
      assert_equal :error, diagnostic.severity
    end
    assert_equal '"yes"', text.byteslice(diagnostics.first.range)
  end

  def test_merge_is_deep_later_wins_and_skips_only_invalid_values
    first = Kochab.parse(<<~JSONC)
      {
        "font_size": 16,
        "minimap": {"enabled": true, "width": 120},
        "code_actions_on_save": ["first"],
        "languages": {"ruby": {"tab_size": 4}, "go": {"tab_size": 8}, "rust": {}},
        "extension": {"old": true}
      }
    JSONC
    second = Kochab.parse(<<~JSONC)
      {
        "font_size": "large",
        "minimap": {"enabled": false, "width": 999},
        "code_actions_on_save": ["second"],
        "languages": {"ruby": {"tab_size": 0}, "go": {"tab_size": 2}, "zig": {"tab_size": 0}},
        "extension": {"new": true}
      }
    JSONC

    result = @schema.merge(first, second)
    assert_equal 16, result["font_size"]
    assert_equal({"enabled" => false, "width" => 120}, result["minimap"])
    assert_equal ["second"], result["code_actions_on_save"]
    assert_equal 4, result.dig("languages", "ruby", "tab_size")
    assert_equal 2, result.dig("languages", "go", "tab_size")
    assert_equal 2, result.dig("languages", "rust", "tab_size")
    assert_equal 2, result.dig("languages", "zig", "tab_size")
    assert_equal({"old" => true, "new" => true}, result["extension"])
  end

  def test_json_schema_subset_supports_nested_values_arrays_and_local_refs
    schema = Kochab::Schema.from_json_schema({
      "type" => "object",
      "required" => ["mode"],
      "properties" => {
        "mode" => {"$ref" => "#/$defs/mode"},
        "names" => {"type" => "array", "items" => {"type" => "string"}, "maxItems" => 2},
        "panel" => {"type" => "object", "additionalProperties" => false,
          "properties" => {"size" => {"type" => "number", "exclusiveMinimum" => 0}}}
      },
      "$defs" => {"mode" => {"type" => "string", "enum" => %w[light dark], "default" => "dark"}}
    })
    document = Kochab.parse('{"mode":"blue","names":["a","b","c"],"panel":{"size":0,"extra":true}}')

    assert_equal({"mode" => "dark"}, schema.defaults)
    assert_equal [["mode"], ["names"], ["panel", "size"], ["panel", "extra"]], schema.validate(document).map(&:path)
    assert_equal "dark", schema.merge(document)["mode"]
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema({"type" => "string"}) }

    required = Kochab::Schema.from_json_schema({"type" => "object", "required" => ["name"],
      "properties" => {"name" => {"type" => "string"}}})
    assert_empty required.defaults
    assert_equal [["name"]], required.validate(Kochab.parse("{}")).map(&:path)

    root_default = Kochab::Schema.from_json_schema({"type" => "object", "default" => {"name" => "Kochab"},
      "properties" => {"name" => {"type" => "string"}}})
    assert_equal({"name" => "Kochab"}, root_default.defaults)
  end

  def test_json_schema_keywords_accept_and_reject_values
    {
      {"const" => nil} => [["null"], ["0"]],
      {"const" => 1} => [["1", "1.0"], ["true", "2"]],
      {"multipleOf" => 0.1} => [["0.3", "1", '"x"'], ["0.35"]],
      {"pattern" => "^a.c$"} => [['"abc"', "1"], ['"abcd"', '"x\\nabc"']],
      {"pattern" => "b[$^]"} => [['"ab$c"'], ['"ab"']],
      {"uniqueItems" => true} => [["[1,2]", '[1,"1"]', "[1,1.5]"], ["[1,1.0]", '[{"a":1},{"a":1.0}]']],
      {"contains" => {"type" => "string"}} => [['[1,"a"]'], ["[]", "[1]"]],
      {"contains" => {"const" => 1}, "minContains" => 0, "maxContains" => 1} => [["[]", "[1]"], ["[1,1]"]],
      {"prefixItems" => [{"type" => "string"}], "items" => false} => [["[]", '["a"]'], ["[1]", '["a",1]']],
      {"items" => [{"type" => "string"}], "additionalItems" => {"type" => "integer"}} => [['["a",1]'], ['["a","b"]']],
      {"propertyNames" => {"maxLength" => 1}} => [['{"a":1}'], ['{"ab":1}']],
      {"dependentRequired" => {"a" => ["b"]}} => [['{"b":1}', '{"a":1,"b":1}'], ['{"a":1}']],
      {"dependentSchemas" => {"a" => {"properties" => {"b" => {"type" => "integer"}}}}} => [['{"b":"x"}', '{"a":1,"b":1}', "1"], ['{"a":1,"b":"x"}']],
      {"dependencies" => {"a" => ["b"], "b" => {"maxProperties" => 2}, "c" => false}} =>
        [['{"b":1}', '{"a":1,"b":1}', '"a"'], ['{"a":1}', '{"a":1,"b":1,"d":1}', '{"c":1}']],
      {"allOf" => [{"minimum" => 1}, {"maximum" => 3}]} => [["2"], ["0", "4"]],
      {"anyOf" => [{"type" => "string"}, {"minimum" => 3}]} => [['"a"', "3"], ["2"]],
      {"oneOf" => [{"type" => "integer"}, {"minimum" => 3}]} => [["2", "3.5"], ["3", "2.5"]],
      {"not" => {"type" => "string"}} => [["1"], ['"a"']],
      {"if" => {"minimum" => 10}, "then" => {"multipleOf" => 10}, "else" => {"minimum" => 1}} => [["20", "1"], ["11", "0"]],
      {"allOf" => [{"contains" => {"type" => "string"}}], "unevaluatedItems" => false} => [['["a"]'], ['["a",1]']],
      {"minProperties" => 1} => [["5", '{"a":1}'], ["{}"]],
      {"minLength" => 3.0} => [['"abc"'], ['"ab"']],
      {"exclusiveMinimum" => true, "uniqueItems" => false} => [["0", "[1,1]"], []],
      true => [["1"], []],
      false => [[], ["1", "null"]]
    }.each do |keywords, (accepted, rejected)|
      schema = Kochab::Schema.from_json_schema({"type" => "object", "properties" => {"v" => keywords}}, strict: true)
      accepted.each { |source| assert_empty schema.validate(Kochab.parse(%({"v":#{source}}))), "#{keywords} #{source}" }
      rejected.each { |source| refute_empty schema.validate(Kochab.parse(%({"v":#{source}}))), "#{keywords} #{source}" }
    end
  end

  def test_json_schema_alternatives_report_the_nested_problem
    %w[anyOf oneOf].each do |keyword|
      schema = Kochab::Schema.from_json_schema({"type" => "object", "properties" => {
        "tab" => {keyword => [{"type" => "integer"}, {"type" => "object", "properties" => {"size" => {"type" => "integer"}}}]}
      }}, strict: true)
      source = '{"tab":{"size":"wide"}}'
      diagnostic = schema.validate(Kochab.parse(source)).fetch(0)

      assert_equal %w[tab size], diagnostic.path
      assert_equal '"wide"', source.byteslice(diagnostic.range)
      assert_equal [["tab"]], schema.validate(Kochab.parse('{"tab":null}')).map(&:path)
    end
  end

  def test_json_schema_reports_names_and_numbers_outside_json
    schema = Kochab::Schema.from_json_schema({"properties" => {"names" => {"propertyNames" => {"maxLength" => 1}}, "n" => {"multipleOf" => 1}}}, strict: true)
    source = '{"names":{"ab":1},"n":Infinity}'
    problems = schema.validate(Kochab.parse(source, allow_nan: true))
    assert_equal [%w[names ab], ["n"]], problems.map(&:path)
    assert_equal ['"ab"', "Infinity"], problems.map { |problem| source.byteslice(problem.range) }
  end

  def test_json_schema_pattern_properties_describe_merge_and_validate
    schema = Kochab::Schema.from_json_schema({"type" => "object", "additionalProperties" => false,
      "properties" => {"x_max" => {"maximum" => 9}},
      "patternProperties" => {"^x_" => {"type" => "integer", "description" => "extension"}}}, strict: true)
    document = Kochab.parse('{"x_a":1,"x_b":"no","x_max":"no","y":1}')

    assert_equal [["x_b"], ["x_max"], ["y"]], schema.validate(document).map(&:path)
    assert_equal({"x_a" => 1}, schema.merge(document))
    assert_equal "extension", schema.describe(["x_a"]).description
    assert_nil schema.describe(["y"])
    assert_nil schema.describe([0])
  end

  def test_json_schema_keywords_beside_a_reference_apply
    schema = Kochab::Schema.from_json_schema({"type" => "object", "$defs" => {"a b" => {"type" => "integer", "description" => "shared"}},
      "properties" => {"n" => {"$ref" => "#/$defs/a%20b", "maximum" => 3, "default" => 2, "description" => "own"}}}, strict: true)

    assert_equal({"n" => 2}, schema.defaults)
    assert_equal "own", schema.describe(["n"]).description
    assert_equal [["n"]], schema.validate(Kochab.parse('{"n":4}')).map(&:path)
    assert_equal [["n"]], schema.validate(Kochab.parse('{"n":"x"}')).map(&:path)
  end

  def test_json_schema_references_by_name
    source = {"type" => "object", "$defs" => {"new" => {"$anchor" => "size", "type" => "integer"}, "old" => {"$id" => "#mode", "enum" => %w[a b]}},
      "properties" => {"n" => {"$ref" => "#size"}, "m" => {"$ref" => "#mode"}}}
    [true, false].each do |strict|
      schema = Kochab::Schema.from_json_schema(source, strict: strict)
      assert_empty schema.validate(Kochab.parse('{"n":4,"m":"a"}'))
      assert_equal [["n"], ["m"]], schema.validate(Kochab.parse('{"n":"4","m":"c"}')).map(&:path)
    end
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema(source.merge("properties" => {"n" => {"$ref" => "#none"}})) }
  end

  def test_json_schema_references_by_uri
    sizes = {"definitions" => {"size" => {"type" => "integer", "maximum" => 9}, "none" => {"$ref" => "#/definitions/size"}}}
    source = {"$id" => "https://example.com/app/settings.json", "$defs" => {"bundled" => {"$id" => "/mode.json", "enum" => %w[a b]}},
      "properties" => {"n" => {"$ref" => "../sizes.json#/definitions/none"}, "m" => {"$ref" => "https://example.com/mode.json"}}}
    document = Kochab.parse('{"n":10,"m":"c"}')
    schemas = {"https://example.com/sizes.json" => sizes}
    [schemas, schemas.method(:[])].product([true, false]) do |lookup, strict|
      schema = Kochab::Schema.from_json_schema(source, strict: strict, schemas: lookup)
      assert_equal [["n"], ["m"]], schema.validate(document).map(&:path)
    end
    error = assert_raises(ArgumentError) { Kochab::Schema.from_json_schema(source) }
    assert_includes error.message, "https://example.com/sizes.json"
  end

  def test_json_schema_names_inside_plain_values_are_not_schemas
    source = {"properties" => {"n" => {"$ref" => "#size"}, "const" => {"$anchor" => "size", "type" => "integer"}},
      "$defs" => {"a" => {"enum" => [{"$anchor" => "size", "type" => "string"}]}}}
    schema = Kochab::Schema.from_json_schema(source, strict: true)
    assert_equal [["n"]], schema.validate(Kochab.parse('{"n":"x"}')).map(&:path)
  end

  def test_json_schema_draft_4_bounds_and_names
    schema = Kochab::Schema.from_json_schema({"$schema" => "http://json-schema.org/draft-04/schema#", "definitions" => {"n" => {"id" => "#n",
      "minimum" => 1, "exclusiveMinimum" => true, "maximum" => 3, "exclusiveMaximum" => false}}, "properties" => {"n" => {"$ref" => "#n"}}})
    results = %w[1 2 3 4].map { |value| schema.validate(Kochab.parse(%({"n":#{value}}))).empty? }
    assert_equal [false, true, true, false], results
  end

  def test_json_schema_entries_that_nothing_looked_at
    base = {"type" => "object", "properties" => {"a" => true}}
    source = {"$ref" => "#/$defs/base", "$defs" => {"base" => base}, "properties" => {"b" => true, "list" => {"prefixItems" => [true],
      "contains" => {"type" => "string"}, "minContains" => 0, "unevaluatedItems" => false}},
      "anyOf" => [{"properties" => {"c" => {"type" => "integer"}}}, {"properties" => {"d" => {"type" => "integer"}}}], "unevaluatedProperties" => false}
    schema = Kochab::Schema.from_json_schema(source, strict: true)
    paths = ->(text) { schema.validate(Kochab.parse(text)).map(&:path) }

    assert_empty paths.call('{"a":1,"b":1,"c":1,"d":1}')
    assert_equal [["c"], ["x"]], paths.call('{"a":1,"c":"no","d":1,"x":1}')
    assert_equal [["list", 2]], paths.call('{"list":[1,"a",2]}')
    assert_equal ["Unexpected entry", "Unknown field"], schema.validate(Kochab.parse('{"list":[1,2],"x":1}')).map(&:message)

    typed = Kochab::Schema.from_json_schema({"properties" => {"a" => true}, "unevaluatedProperties" => {"type" => "integer"}}, strict: true)
    assert_equal [["y"]], typed.validate(Kochab.parse('{"a":"x","x":1,"y":"z"}')).map(&:path)
  end

  def test_json_schema_entries_left_over_in_deep_documents
    node = {"unevaluatedProperties" => false, "anyOf" => [{"properties" => {"list" => {"contains" => {"$ref" => "#/$defs/node"}, "unevaluatedItems" => false}}}]}
    schema = Kochab::Schema.from_json_schema({"type" => "object", "$ref" => "#/$defs/node", "$defs" => {"node" => node}}, strict: true)
    assert_empty schema.validate(Kochab.parse('{"list":[' * 40 + "{}" + "]}" * 40))
  end

  def test_strict_json_schema_roots_that_also_accept_other_values
    schema = Kochab::Schema.from_json_schema({"oneOf" => [{"type" => "object", "required" => ["a"]}, {"type" => "string"}]}, strict: true)
    assert_empty schema.validate(Kochab.parse('"name"'))
    assert_empty schema.validate(Kochab.parse('{"a":1}'))
    refute_empty schema.validate(Kochab.parse("{}"))
    refute_empty schema.validate(Kochab.parse("1"))
    assert_equal({"b" => 1}, schema.merge("b" => 1))
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema({"type" => "string"}, strict: true) }
  end

  def test_json_schema_patterns_follow_ecma_262
    schema = Kochab::Schema.from_json_schema({"properties" => {"a" => {"pattern" => "^[\\s\\d]+$"}, "b" => {"pattern" => "^.$"}, "c" => {"pattern" => "^\\S\\.$"}}}, strict: true)
    assert_empty schema.validate(Kochab.parse(%({"a":"1 \u00a02","b":"x","c":"x."})))
    problems = schema.validate(Kochab.parse(%({"a":"x","b":"\\r","c":"\u00a0."})))
    assert_equal [["a"], ["b"], ["c"]], problems.map(&:path)
    assert_equal 'Must match "^.$"', problems[1].message
  end

  def test_json_schema_keywords_beyond_the_basic_subset_need_strict
    value = {"anyOf" => [{"$ref" => "https://example.com/schema.json"}], "pattern" => "^a", "required" => ["a"]}
    source = {"type" => "object", "properties" => {"v" => value}, "patternProperties" => {"^x" => {"type" => "integer"}}}
    schema = Kochab::Schema.from_json_schema(source)
    document = Kochab.parse('{"v":{},"x":"text"}')

    assert_empty schema.validate(document)
    assert_equal document.value, schema.merge(document)
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema(source, strict: true) }
    [true, {"items" => true}].each do |property|
      assert_raises(TypeError) { Kochab::Schema.from_json_schema({"type" => "object", "properties" => {"v" => property}}) }
    end
  end

  def test_strict_json_schemas_reject_expressions_and_loops_that_cannot_run
    value = ->(keywords) { {"type" => "object", "properties" => {"v" => keywords}} }
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema(value.call({"pattern" => "[^]"}), strict: true) }
    assert_raises(TypeError) { Kochab::Schema.from_json_schema(value.call({"anyOf" => []}), strict: true) }
    loop = {"type" => "object", "allOf" => [{"$ref" => "#/$defs/a"}], "$defs" => {"a" => {"anyOf" => [{"$ref" => "#/$defs/a"}]}}}
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema(loop, strict: true) }
  end

  def test_json_schema_patterns_have_a_time_limit
    skip "Regexp.timeout requires Ruby 3.2" unless Regexp.respond_to?(:timeout)

    schema = Kochab::Schema.from_json_schema({"type" => "object",
      "properties" => {"v" => {"type" => "string", "pattern" => "^(a+)+\\1[bc]$"}}}, strict: true)
    assert_equal [["v"]], schema.validate(Kochab.parse(%({"v":"#{"a" * 64}"}))).map(&:path)
  end

  def test_schema_definition_rejects_invalid_defaults_and_arguments
    assert_raises(ArgumentError) { Kochab::Schema.define { integer "n", default: "one" } }
    assert_raises(ArgumentError) { Kochab::Schema.define { enum "x", values: [] } }
    assert_raises(ArgumentError) { Kochab::Schema.define { array "x", items: :missing } }
    assert_raises(TypeError) { @schema.validate({}) }
    assert_raises(TypeError) { @schema.merge([]) }
    assert_equal @schema.defaults, @schema.merge(Kochab.parse("[]"))
    assert_raises(TypeError) { @schema.describe("font_size") }
    assert_raises(FrozenError) { @schema.describe(["code_actions_on_save"]).default << "fix" }
    assert_raises(TypeError) { Kochab::Schema.define { integer "n", minimum: "zero" } }
    assert_raises(TypeError) { Kochab::Schema.define { string "x", deprecated: nil } }

    description = +"Stable"
    schema = Kochab::Schema.define { string "x", description: description }
    description.replace("Changed")
    assert_equal "Stable", schema.describe(["x"]).description
    assert schema.describe(["x"]).description.frozen?
  end

  def test_recursive_json_schema_references_validate_every_name_they_are_used_under
    tree = {"type" => "object", "properties" => {"size" => {"type" => "integer"},
      "left" => {"$ref" => "#/$defs/tree"}, "right" => {"$ref" => "#/$defs/tree"}}}
    schema = Kochab::Schema.from_json_schema({"type" => "object", "$defs" => {"tree" => tree},
      "properties" => {"top" => {"$ref" => "#/$defs/tree"}}})
    document = Kochab.parse('{"top":{"left":{"size":"x"},"right":{"right":{"size":"y"}}}}')
    assert_equal [%w[top left size], %w[top right right size]], schema.validate(document).map(&:path)

    rooted = Kochab::Schema.from_json_schema({"type" => "object",
      "properties" => {"child" => {"$ref" => "#"}, "size" => {"type" => "integer"}}})
    document = Kochab.parse('{"size":1,"child":{"child":{"size":"x"}}}')
    assert_equal [%w[child child size]], rooted.validate(document).map(&:path)
    assert_equal({"size" => 1}, rooted.merge(document))
    assert_equal :object, rooted.describe(["child"]).type
  end

  def test_json_schema_definitions_that_all_refer_to_each_other_compile
    names = Array.new(30) { |index| "d#{index}" }
    references = names.to_h { |name| [name, {"$ref" => "#/$defs/#{name}"}] }
    definitions = names.to_h do |name|
      [name, {"type" => "object", "description" => name, "properties" => references.merge("size" => {"type" => "integer"})}]
    end
    source = {"type" => "object", "$defs" => definitions, "properties" => {"top" => {"$ref" => "#/$defs/d0"}}}

    [false, true].each do |strict|
      schema = Kochab::Schema.from_json_schema(source, strict: strict)
      assert_empty schema.defaults
      assert_equal [%w[top d1 d2 size]], schema.validate(Kochab.parse('{"top":{"d1":{"d2":{"size":"x"}}}}')).map(&:path)
      assert_equal [%w[top d2 d1], "d1"], schema.describe(%w[top d2 d1]).to_a.values_at(0, 3)
      assert_equal [%w[top d2], "d2"], schema.describe(%w[top d2 d1 d2]).to_a.values_at(0, 3)
    end
  end

  def test_json_schema_fields_cover_every_path_through_shared_definitions
    pair = {"type" => "object", "properties" => {"left" => {"$ref" => "#/$defs/leaf"}, "right" => {"$ref" => "#/$defs/leaf"}}}
    schema = Kochab::Schema.from_json_schema({"type" => "object",
      "$defs" => {"leaf" => {"type" => "integer", "default" => 1}, "pair" => pair},
      "properties" => {"a" => {"$ref" => "#/$defs/pair"}, "b" => {"type" => "array", "items" => {"$ref" => "#/$defs/pair"}}}}).freeze

    assert_equal [["a"], %w[a left], %w[a right], ["b"], ["b", 0], ["b", 0, "left"], ["b", 0, "right"]], schema.fields.map(&:path)
    assert_equal({"a" => {"left" => 1, "right" => 1}}, schema.defaults)
    assert_equal ["b", 0, "right"], schema.describe(["b", 7, "right"]).path
    assert schema.fields.all? { |field| field.frozen? && field.path.frozen? }
  end

  def test_json_schema_references_and_constraints_are_checked_at_compile_time
    target = {"type" => "object", "properties" => {"count" => {"type" => "integer", "default" => 1}}}
    schema = Kochab::Schema.from_json_schema({"$ref" => "#/$defs/root", "$defs" => {"root" => target}})
    assert_equal({"count" => 1}, schema.defaults)

    node = {"type" => "object", "properties" => {}}
    node["properties"]["next"] = {"$ref" => "#/$defs/node"}
    recursive = Kochab::Schema.from_json_schema({"type" => "object", "properties" => {"node" => node}, "$defs" => {"node" => node}})
    assert_empty recursive.validate(Kochab.parse('{"node":{"next":{"next":{}}}}'))

    assert_raises(TypeError) do
      Kochab::Schema.from_json_schema({"type" => "object", "properties" => {"n" => {"type" => "integer", "minimum" => "zero"}}})
    end
    assert_raises(TypeError) { Kochab::Schema.from_json_schema({"type" => "object", "maxProperties" => -1}) }

    looped = {"$ref" => "#/$defs/loop"}
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema(looped.merge("$defs" => {"loop" => looped})) }
  end

  def test_json_schema_limits_at_their_borders
    schema = Kochab::Schema.from_json_schema({"type" => "object", "properties" => {
      "n" => {"type" => "number", "exclusiveMinimum" => 1, "exclusiveMaximum" => 5}, "s" => {"type" => "string", "minLength" => 2},
      "a" => {"type" => "array", "minItems" => 1, "maxItems" => 2}
    }}, strict: true)
    ['{"n":4.9}', '{"n":1.1}', '{"s":"ab"}', '{"a":[1]}', '{"a":[1,2]}'].each { |text| assert_empty schema.validate(Kochab.parse(text)), text }
    {'{"n":5}' => 5...6, '{"n":1}' => 5...6, '{"s":"a"}' => 5...8, '{"a":[]}' => 5...7, '{"a":[1,2,3]}' => 5...12}.each do |text, range|
      diagnostics = schema.validate(Kochab.parse(text))
      assert_equal [[[text[2]], range]], diagnostics.map { |diagnostic| [diagnostic.path, diagnostic.range] }, text
    end
  end

  def test_dsl_describes_every_kind_of_field
    values = %w[a b]
    schema = Kochab::Schema.define do
      number "ratio", minimum: 0.5, deprecated: true
      enum "flag", values: [true, false]
      enum "mixed", values: ["a", 1]
      enum "name", values: values
      array "list", items: :string
      map "counts", value: :integer
      map "tables", value: ->(table) { table.integer "size" }
      object("panel") { boolean "open" }
    end
    values << "c"
    field = ->(*path) { schema.describe(path) }

    assert_equal [:number, :boolean, :any, :string], %w[ratio flag mixed name].map { |name| field.call(name).type }
    assert_equal [true, false], [field.call("ratio").deprecated, field.call("list", 0).deprecated]
    assert_equal %w[a b], field.call("name").enum
    assert field.call("name").enum.first.frozen?
    assert_equal [:string, :string, ["list", 0]], [field.call("list").items, field.call("list", 3).type, field.call("list", 3).path]
    assert_equal [:integer, [%w[tables * size]]], [field.call("counts").items.type, field.call("tables").items.map(&:path)]
    [["list", -1], ["list", "x"], ["missing", "x"]].each { |path| assert_nil schema.describe(path) }
    document = Kochab.parse('{"ratio":"x","flag":true,"panel":{"open":true}}')
    assert_equal [["ratio"]], schema.validate(document).map(&:path)
  end

  def test_dsl_rejects_invalid_definitions
    {
      ArgumentError => [->(s) { s.object "x" }, ->(s) { 2.times { s.string "x" } }, ->(s) { s.map "x", value: :integer, default: {1 => 1} }],
      TypeError => [->(s) { s.string "" }, ->(s) { s.string :x }, ->(s) { s.string "x", description: 1 }]
    }.each { |error, blocks| blocks.each { |block| assert_raises(error) { Kochab::Schema.define(&block) } } }
    assert_raises(ArgumentError) { Kochab::Schema.define }
  end

  def test_merge_adds_an_object_only_when_something_in_it_is_valid
    schema = Kochab::Schema.define do
      object("panel") { integer "size" }
      map "tables", value: ->(table) { table.integer "size", default: 2 }
      object("fixed") { integer "size", default: 1 }
    end
    {
      {"panel" => {}} => {"panel" => {}},
      {"panel" => {"extra" => 1}} => {"panel" => {"extra" => 1}},
      {"panel" => {"size" => "x"}} => {},
      {"tables" => {}} => {"tables" => {}},
      {"tables" => {"a" => 1}} => {},
      {"tables" => {1 => {}, "a" => {}}} => {"tables" => {"a" => {"size" => 2}}},
      {"fixed" => 1} => {}
    }.each { |layer, expected| assert_equal({"fixed" => {"size" => 1}}.merge(expected), schema.merge(layer), layer.inspect) }
  end

  def test_json_schema_fields_describe_the_source
    source = {"type" => "object", "properties" => {
      "mode" => {"type" => %w[string null], "enum" => ["a", nil], "default" => "a", "description" => +"Mode"},
      "list" => {"type" => "array", "items" => {"type" => "string"}},
      "sizes" => {"dependentRequired" => {"a" => ["b"]}}
    }}
    schema = Kochab::Schema.from_json_schema(source, strict: true)
    source["properties"]["mode"]["enum"] << "b"
    source["properties"]["mode"]["description"] << "l"
    source["properties"]["sizes"]["dependentRequired"]["a"] << "c"

    assert_equal [%i[string null], "a", "Mode", ["a", nil], false], schema.describe(["mode"]).to_a.values_at(1, 2, 3, 4, 8)
    assert_equal :string, schema.describe(["list"]).items
    problems = schema.validate(Kochab.parse('{"mode":"b","sizes":{"a":1}}'))
    assert_equal [["mode"], %w[sizes b]], problems.map(&:path)
    assert_empty schema.validate(Kochab.parse('{"mode":null,"sizes":{"c":1}}'))
    assert_equal [["mode"]], schema.validate(Kochab.parse('{"mode":1}')).map(&:path)
  end

  def test_json_schema_shared_definitions_keep_what_stands_beside_the_reference
    source = {"type" => "object", "$defs" => {"n" => {"type" => "integer", "description" => "shared"}}, "properties" => {
      "a" => {"$ref" => "#/$defs/n"}, "b" => {"$ref" => "#/$defs/n", "description" => "own"}, "c" => {"$ref" => "#/$defs/n", "maximum" => 3}}}
    schema = Kochab::Schema.from_json_schema(source, strict: true)
    assert_equal %w[shared own shared], %w[a b c].map { |name| schema.describe([name]).description }
    assert_equal [:integer] * 3, %w[a b c].map { |name| schema.describe([name]).type }
    document = Kochab.parse('{"a":4,"b":4,"c":4}')
    assert_equal [["c"]], schema.validate(document).map(&:path)
    assert_empty Kochab::Schema.from_json_schema(source).validate(document)
  end

  def test_json_schema_defaults_and_fields_of_definitions_inside_themselves
    tree = {"type" => "object", "properties" => {"size" => {"type" => "integer", "default" => 1}, "left" => {"$ref" => "#/$defs/tree"}}}
    schema = Kochab::Schema.from_json_schema({"type" => "object", "$defs" => {"tree" => tree},
      "properties" => {"a" => {"$ref" => "#/$defs/tree"}, "b" => {"$ref" => "#/$defs/tree"}}})
    assert_equal({"a" => {"size" => 1}, "b" => {"size" => 1}}, schema.defaults)
    assert_equal [["a"], %w[a size], ["b"], %w[b size]], schema.fields.map(&:path)
    assert_equal ["a"], schema.describe(%w[a left]).path
  end

  def test_json_schema_references_into_arrays_and_embedded_schemas
    list = Array.new(12) { |index| {"const" => index} }
    source = {"$defs" => {"list" => {"anyOf" => list}, "named" => {"allOf" => [{"$anchor" => "size", "type" => "integer"}]}, "" => {"type" => "string"}},
      "properties" => {"index" => {"$ref" => "#/$defs/list/anyOf/10"}, "name" => {"$ref" => "#size"}, "empty" => {"$ref" => "#/$defs/"},
        "own" => {"$id" => "https://example.com/own.json", "allOf" => [{"$ref" => "#/$defs/named"}]}}}
    schema = Kochab::Schema.from_json_schema(source, strict: true)
    assert_empty schema.validate(Kochab.parse('{"index":10,"name":1,"empty":"","own":1}'))
    problems = schema.validate(Kochab.parse('{"index":11,"name":"x","empty":1,"own":"x"}'))
    assert_equal [["index"], ["name"], ["empty"], ["own"]], problems.map(&:path)

    old = {"$schema" => "http://json-schema.org/draft-04/schema#", "properties" => {"n" => {"$ref" => "https://example.com/other.json#size"}}}
    other = {"definitions" => {"size" => {"id" => "#size", "type" => "integer"}}}
    schema = Kochab::Schema.from_json_schema(old, schemas: {"https://example.com/other.json" => other})
    assert_equal [["n"]], schema.validate(Kochab.parse('{"n":"x"}')).map(&:path)
  end

  def test_json_schema_dynamic_references_need_strict
    source = {"type" => "object", "$defs" => {"n" => {"$dynamicAnchor" => "n", "type" => "integer"}}, "properties" => {"v" => {"$dynamicRef" => "#n"}}}
    document = Kochab.parse('{"v":"x"}')
    assert_equal [["v"]], Kochab::Schema.from_json_schema(source, strict: true).validate(document).map(&:path)
    assert_empty Kochab::Schema.from_json_schema(source).validate(document)
  end

  def test_json_schema_rejects_keywords_of_the_wrong_type
    {
      TypeError => [{"description" => 1}, {"pattern" => 1}, {"deprecated" => "yes"}, {"uniqueItems" => 1}, {"properties" => []},
        {"patternProperties" => []}, {"properties" => {1 => {}}}, {"required" => "a"}, {"required" => [1]}, {"items" => nil}, {"minLength" => 2.5}],
      ArgumentError => [{"type" => 1}, {"type" => []}, {"multipleOf" => 0}, {"$ref" => 1}]
    }.each do |error, schemas|
      schemas.each do |keywords|
        assert_raises(error, keywords.inspect) { Kochab::Schema.from_json_schema({"type" => "object", "properties" => {"v" => keywords}}, strict: true) }
      end
    end
    assert_raises(TypeError) { Kochab::Schema.from_json_schema(nil) }
    assert_raises(ArgumentError) { Kochab::Schema.from_json_schema({}) }
  end
end
