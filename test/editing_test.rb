# frozen_string_literal: true

require_relative "test_helper"

class EditingTest < Minitest::Test
  def test_set_changes_only_the_value_bytes
    source = "\uFEFF{\r\n\t// keep あ🙂\r\n\t\"editor\" : { /* old */ \"size\" : 12 /* units */ },\r\n} // keep\r\n"
    doc = Kochab.parse(source)
    edit = doc.set(["editor", "size"], 14).fetch(0)
    assert_equal "12", source.byteslice(edit.offset, edit.length)
    updated = Kochab.apply(source, [edit])
    assert_equal source.sub("12", "14"), updated
    assert_equal 14, Kochab.parse(updated).value.dig("editor", "size")
    assert_equal 12, doc.value.dig("editor", "size")
    assert_equal source, doc.text
  end

  def test_insert_preserves_all_existing_bytes
    sources = ['{}', '{ }', '{"a":1}', '{"a":1,}', '{"a":1 /* keep */}',
      "{\n}", "{\n // keep\n}", "{\n  \"a\":1 // keep\n}", "{\n  \"a\":1}",
      "{\r\n\t\"a\":1, // keep\r\n}", '{/* keep */}']
    sources.each do |source|
      doc = Kochab.parse(source)
      edits = doc.insert(["日本語"], "🙂")
      assert edits.all? { |edit| edit.length.zero? }
      updated = Kochab.apply(source, edits)
      result = Kochab.parse(updated)
      assert result.valid?, "#{updated.inspect}: #{result.errors.inspect}"
      assert_equal doc.value.merge("日本語" => "🙂"), result.value
      assert_equal doc.comments.map(&:text), result.comments.map(&:text)
    end
  end

  def test_insert_after_preserves_leading_comments
    source = "{\n  \"a\": 1,\n  // about b\n  \"b\": 2\n}"
    doc = Kochab.parse(source)
    result = Kochab.parse(Kochab.apply(source, doc.insert(["c"], 3, after: "a")))
    assert result.valid?, result.text
    assert_equal %w[a c b], result.value.keys
    assert_equal "// about b", result.root.children.last.leading_comments.first.text
  end

  def test_remove_members_preserves_comments_and_whitespace
    source = "{\n // a\n \"a\":1, /* b */ \"b\":2, // c\n \"c\":3,\n}"
    %w[a b c].each do |key|
      doc = Kochab.parse(source)
      edits = doc.remove([key])
      result = Kochab.parse(Kochab.apply(source, edits))
      assert result.valid?, result.text
      assert_equal doc.value.reject { |name, _| name == key }, result.value
      assert_equal doc.comments.map(&:text), result.comments.map(&:text)
    end
    duplicate = Kochab.parse('{"a":1,"b":0,"a":2}')
    assert_equal({"b" => 0}, Kochab.parse(Kochab.apply(duplicate.text, duplicate.remove(["a"]))).value)
    duplicate = Kochab.parse('{"a":1,"a":2}')
    assert_equal({}, Kochab.parse(Kochab.apply(duplicate.text, duplicate.remove(["a"]))).value)
    assert_empty duplicate.remove(["missing"])
    {'{"b":0,"a":1,"a":2}' => '{"b":0}', '{"a":3,"b":0,"a":1,"a":2,"a":4}' => '{"b":0}', '{"b":0,"a":1,"a":2,}' => '{"b":0,}'}.each do |text, expected|
      assert_equal expected, Kochab.apply(text, Kochab.parse(text).remove(["a"]))
    end
  end

  def test_array_edits_match_ruby_array_operations
    5.times do |index|
      source = '[0, /* one */ 1, 2, 3,]'
      doc = Kochab.parse(source)
      updated = Kochab.apply(source, doc.insert([index], {"あ" => true}))
      result = Kochab.parse(updated)
      assert result.valid?, updated
      assert_equal [0, 1, 2, 3].insert(index, {"あ" => true}), result.value
      next if index == 4

      result = Kochab.parse(Kochab.apply(source, doc.remove([index])))
      assert result.valid?, result.text
      expected = [0, 1, 2, 3]
      expected.delete_at(index)
      assert_equal expected, result.value
    end
    empty = Kochab.parse('[]')
    assert_equal '[1]', Kochab.apply('[]', empty.insert([0], 1))
  end

  def test_apply_validates_overlaps_bounds_and_utf8_boundaries
    edit = ->(offset, length, text) { Kochab::TextEdit.new(offset: offset, length: length, text: text) }
    assert_raises(ArgumentError) { Kochab.apply('abcd', [edit.call(0, 3, ''), edit.call(2, 1, '')]) }
    assert_raises(ArgumentError) { Kochab.apply('a', [edit.call(-1, 1, '')]) }
    assert_raises(ArgumentError) { Kochab.apply('a', [edit.call(0, 2, '')]) }
    assert_raises(ArgumentError) { Kochab.apply('🙂', [edit.call(1, 1, '')]) }
    assert_equal 'a12b', Kochab.apply('ab', [edit.call(1, 0, '1'), edit.call(1, 0, '2')])
    assert_equal 'x', Kochab.apply('🙂', [edit.call(0, 4, 'x')])
  end

  def test_set_can_create_missing_parents
    {
      ["{}", ["a", "b", "c"]] => '{"a": {"b":{"c":1}}}',
      ["{\n  // kept\n  \"a\": {\n    \"x\": 0 // too\n  }\n}\n", ["a", "b", "c"]] =>
        "{\n  // kept\n  \"a\": {\n    \"x\": 0, // too\n    \"b\": {\"c\":1}\n  }\n}\n",
      ['{"a": []}', ["a", 0, "b"]] => '{"a": [{"b":1}]}',
      ['{"a": {"b": 2}}', ["a", "b"]] => '{"a": {"b": 1}}',
      ['{"a": {}}', ["a", "b"]] => '{"a": {"b": 1}}'
    }.each do |(text, path), expected|
      assert_equal expected, Kochab.apply(text, Kochab.parse(text).set(path, 1, create_parents: true))
    end
    doc = Kochab.parse('{"a": 1, "list": []}')
    [["a", "b"], ["a", "b", "c"], ["missing", 0]].each do |path|
      assert_raises(KeyError) { doc.set(path, 1, create_parents: true) }
    end
    assert_raises(IndexError) { doc.set(["list", 3, "b"], 1, create_parents: true) }
  end

  def test_editing_rejects_invalid_paths_and_unsafe_values
    doc = Kochab.parse('{"a":[]}')
    assert_raises(KeyError) { doc.set(["missing", "value"], 1) }
    assert_raises(TypeError) { doc.set([:a], 1) }
    assert_raises(ArgumentError) { doc.insert(["a"], 1) }
    assert_raises(IndexError) { doc.insert(["a", 1], 1) }
    assert_raises(JSON::GeneratorError) { doc.set(["a"], Float::NAN) }
    assert_raises(Kochab::ParseError) { Kochab.parse('{').insert(["a"], 1) }
  end

  def test_format_preserves_comment_tokens_values_and_blank_line_budget
    source = "{\r\n\r\n\r\n// leading\r\n\"a\": [1,2,], /* middle */\r\n\"b\":{\"日本語\": \"🙂\"} // trailing\r\n}"
    original = Kochab.parse(source)
    formatted = Kochab.format(source, indent: 4, keep_blank_lines: 1)
    result = Kochab.parse(formatted)
    assert result.valid?, formatted
    assert_equal original.value, result.value
    assert_equal original.comments.map(&:text), result.comments.map(&:text)
    assert_equal formatted, Kochab.format(formatted, indent: 4, keep_blank_lines: 1)
    refute_includes formatted, "\r\n\r\n\r\n"
    assert_includes formatted, '    "a": ['
    assert_raises(Kochab::ParseError) { Kochab.format('{invalid}') }
    assert_raises(ArgumentError) { Kochab.format('{}', indent: -1) }
  end

  def test_format_lays_out_every_kind_of_token
    source = "\uFEFF{ // top\n\n\n\n\"a\":[1,2 , {}, []], /* b */ \"b\" : {\"c\":null}\n\n,\"d\":[\n// only\n] // end\n}\n"
    assert_equal "\uFEFF" + <<~JSONC, Kochab.format(source)
      { // top

        "a": [
          1,
          2,
          {},
          []
        ], /* b */ "b": {
          "c": null
        },
        "d": [
          // only
        ] // end
      }
    JSONC
    assert_equal "[\r\n    1 /* x */,\r\n    2\r\n]\r\n", Kochab.format("[1 /* x */,\r\n\r\n2]", indent: 4, keep_blank_lines: 0)
    assert_equal "1\n", Kochab.format(" 1 ")
    [{indent: -1}, {indent: "2"}, {keep_blank_lines: -1}, {keep_blank_lines: nil}].each { |options| assert_raises(ArgumentError) { Kochab.format("1", **options) } }
    assert_raises(Kochab::ParseError) { Kochab.format("[") }
  end

  def test_insert_and_remove_name_the_argument_that_is_wrong
    source = '{"a":[1],"b":2}'
    document = Kochab.parse(source)
    assert_equal '{"a":[1],"c": 3, "b":2}', Kochab.apply(source, document.insert(["c"], 3, after: "a"))
    {
      KeyError => [-> { document.insert(["c"], 3, after: "z") }, -> { document.insert(["b", "c"], 3) }],
      ArgumentError => [-> { document.insert(["a", 1], 3, after: "z") }, -> { document.insert(["a"], 3) }, -> { document.remove([]) }],
      IndexError => [-> { document.insert(["a", -1], 3) }, -> { document.insert(["a", 2], 3) }],
      TypeError => [-> { document.insert([1], 3) }, -> { document.insert([], 3) }, -> { document.insert("c", 3) }, -> { document.range_of("a") },
        -> { document.range_of([1]) }, -> { document.range_of(["a", "0"]) }, -> { document.range_of(["a", -1]) }]
    }.each { |error, calls| calls.each_with_index { |call, index| assert_equal error, assert_raises(StandardError, "#{error} #{index}", &call).class } }
    assert_nil document.range_of(["b", "c"])
    assert_raises(Kochab::ParseError) { Kochab.parse('{"a":1,}', trailing_commas: false).remove(["a"]) }
  end

  def test_apply_orders_edits_and_checks_only_text_that_is_utf8
    edit = ->(offset, length, text) { Kochab::TextEdit.new(offset: offset, length: length, text: text) }
    assert_equal "aYXc", Kochab.apply("abc", [edit.call(1, 1, "X"), edit.call(1, 0, "Y")])
    assert_equal "\x81".b, Kochab.apply("\u3042".b, [edit.call(0, 1, ""), edit.call(2, 1, "")])
    assert_raises(ArgumentError) { Kochab.apply("a", [edit.call(1, -1, "")]) }
    assert_raises(ArgumentError) { Kochab.apply("a\u00e9", [edit.call(0, 2, "")]) }
    assert_raises(TypeError) { Kochab.apply(1, []) }
  end

  def test_insert_follows_the_layout_around_it
    {
      ['{"a":1}', ["b"]] => '{"a":1, "b": 2}',
      ['{"a":1 }', ["b"]] => '{"a":1, "b": 2}',
      ['{"a":1,}', ["b"]] => '{"a":1, "b": 2,}',
      ['{"a":{"b":1} }', ["a", "c"]] => '{"a":{"b":1, "c": 2} }',
      ["{/* x */}", ["b"]] => '{/* x */ "b": 2}',
      ["{\n\t\"a\": 1\n}", ["b"]] => "{\n\t\"a\": 1,\n\t\"b\": 2\n}",
      ["{\n  \"x\": {\n  \"a\": 1\n  }\n}", ["x", "b"]] => "{\n  \"x\": {\n  \"a\": 1,\n    \"b\": 2\n  }\n}",
      ["{\n  \"a\": 1\n      }", ["b"]] => "{\n  \"a\": 1,\n      \n  \"b\": 2\n}",
      ["[1]", [0]] => "[2, 1]"
    }.each { |(source, path), expected| assert_equal expected, Kochab.apply(source, Kochab.parse(source).insert(path, 2)) }

    source = '{"a":1,"b":2,"c":3}'
    assert_equal '{"a":1,"d": 4, "b":2,"c":3}', Kochab.apply(source, Kochab.parse(source).insert(["d"], 4, after: "a"))
    assert_raises(Kochab::ParseError) { Kochab.parse("").set(["a"], 1, create_parents: true) }
  end

  def test_format_accepts_zero_and_keeps_a_token_out_of_a_line_comment
    assert_equal "[\n1 // x\n,\n2\n]\n", Kochab.format("[1 // x\n,2]", indent: 0, keep_blank_lines: 0)
  end
end
