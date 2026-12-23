# frozen_string_literal: true

module Kochab
  class Schema
    # Compiles the documented JSON Schema subset into internal rules.
    class JsonCompiler
      BASIC = %w[type properties additionalProperties required items default description deprecated enum
        minimum maximum exclusiveMinimum exclusiveMaximum minItems maxItems minLength maxLength
        minProperties maxProperties].freeze
      ANNOTATIONS = %w[title description default deprecated examples readOnly writeOnly
        $comment $schema $id $defs definitions].freeze
      PATTERN_SECONDS = 1

      def initialize(root, strict:)
        @root, @strict = root, strict
        @active = {}
        @applied = {}
      end

      def compile_root
        raise ArgumentError, "JSON Schema root must be an object" unless infer_type(resolve(@root).first) == :object

        root = compile(@root, [])
        reject_cycles
        root
      end

      private

      # A schema at a property, item, or map position has a path and metadata of
      # its own. A schema applied to the same value as its parent (allOf, not, and
      # so on) only validates, so it is compiled once and shared.
      def compile(schema, path, applied: false)
        target, annotations, assertions = resolve(schema)
        memo = applied ? @applied : @active
        ids = [schema.object_id]
        ids << target.object_id if annotations.empty? && assertions.empty?
        ids.each { |id| return memo[id] if memo.key?(id) }

        source = @strict ? target.merge(annotations) : target.slice(*BASIC)
        validate_keywords(source)
        type = applied ? Schema.normalize_type(source["type"] || :any) : infer_type(source)
        field = applied || !path.empty? ? public_field(source, path, type) : nil
        rule = Schema.rule(field, type)
        rule.default_set = source.key?("default")
        rule.default = Schema.frozen_copy(source["default"])
        # A reference back to the root gets a field of its own, which the root lacks.
        ids.each { |id| memo[id] = rule } if applied || !path.empty?

        nested = ->(child, part) { compile(child, path + [part], applied: applied) }
        rule.children = source.fetch("properties", {}).to_h { |name, child| [name, nested.call(child, name)] }.freeze
        rule.patterns = source.fetch("patternProperties", {}).map { |name, child| [regexp(name), nested.call(child, "*")] }.freeze
        compile_items(rule, source, nested)
        additional = source.fetch("additionalProperties", true)
        rule.additional = additional.is_a?(Hash) ? nested.call(additional, "*") : additional
        rule.required = source.fetch("required", []).dup.freeze
        rule.constraints = constraints(source).merge(applied_rules(source, assertions, path)).freeze
        ids.each { |id| memo.delete(id) } unless applied
        rule
      end

      def compile_items(rule, source, nested)
        items = source["items"]
        # Before draft 2020-12, positional schemas were an Array in "items".
        prefix, rest = items.is_a?(Array) ? [items, source["additionalItems"]] : [source.fetch("prefixItems", []), items]
        rule.prefix = prefix.each_with_index.map { |child, index| nested.call(child, index) }.freeze
        rule.item = nested.call(rest, prefix.length) unless rest.nil?
      end

      def applied_rules(source, assertions, path)
        apply = ->(schema) { compile(schema, path, applied: true) }
        rules = {all_of: source.fetch("allOf", []) + assertions, any_of: source["anyOf"], one_of: source["oneOf"]}
          .transform_values { |schemas| schemas&.map(&apply)&.freeze }
        {not: "not", if: "if", then: "then", else: "else", contains: "contains", property_names: "propertyNames"}
          .each { |name, keyword| rules[name] = apply.call(source[keyword]) if source.key?(keyword) }
        rules
      end

      # Follows references. Annotations beside "$ref" replace the target's, and
      # assertions beside it apply in addition to the target.
      def resolve(schema)
        annotations, assertions, seen = {}, [], {}
        while (schema = hash_schema(schema)).key?("$ref")
          raise ArgumentError, "Circular JSON Schema reference" if seen[schema.object_id]

          seen[schema.object_id] = true
          target = reference(schema["$ref"])
          next schema = target unless @strict

          annotations = schema.slice(*ANNOTATIONS).merge(annotations)
          beside = schema.except("$ref", *ANNOTATIONS)
          assertions << beside unless beside.empty?
          schema = target
        end
        [schema, annotations, assertions]
      end

      def hash_schema(schema)
        case schema
        when Hash then return schema
        when true then return ANYTHING if @strict
        when false then return NOTHING if @strict
        end
        raise TypeError, "JSON Schema entries must be Hash values#{" or booleans" if @strict}"
      end

      ANYTHING = {}.freeze
      NOTHING = {"not" => ANYTHING}.freeze
      private_constant :ANYTHING, :NOTHING

      # Schemas that only apply each other to one value would never finish.
      def reject_cycles
        states = {}.compare_by_identity
        visit = lambda do |rule|
          raise ArgumentError, "Circular JSON Schema reference" if states[rule] == :open
          next if states[rule]

          states[rule] = :open
          rule.constraints.values_at(:all_of, :any_of, :one_of, :not, :if, :then, :else).flatten.compact.each(&visit)
          states[rule] = :done
        end
        @applied.each_value(&visit)
      end

      def infer_type(schema)
        type = schema["type"]
        type ||= "object" if schema.key?("properties") || schema.key?("additionalProperties")
        Schema.normalize_type(type || :any)
      end

      def public_field(schema, path, type)
        items = schema["items"].is_a?(Hash) ? Schema.normalize_type(schema["items"]["type"] || :any) : nil
        Field.new(path: Schema.frozen_copy(path), type: type, default: schema.key?("default") ? Schema.frozen_copy(schema["default"]) : nil,
          description: schema["description"] && Schema.frozen_copy(schema["description"]),
          enum: schema["enum"] && Schema.frozen_copy(schema["enum"]),
          minimum: schema["minimum"], maximum: schema["maximum"], items: items,
          deprecated: schema.fetch("deprecated", false)).freeze
      end

      def constraints(schema)
        # const permits null, so its presence is recorded by wrapping the value.
        {strict: @strict, enum: schema["enum"] && Schema.frozen_copy(schema["enum"]), const: schema.key?("const") ? [Schema.frozen_copy(schema["const"])] : nil,
         minimum: schema["minimum"], maximum: schema["maximum"],
         exclusive_minimum: schema["exclusiveMinimum"], exclusive_maximum: schema["exclusiveMaximum"],
         multiple_of: schema["multipleOf"], pattern: schema["pattern"] && regexp(schema["pattern"]),
         min_items: schema["minItems"], max_items: schema["maxItems"], unique_items: schema["uniqueItems"],
         min_contains: schema["minContains"], max_contains: schema["maxContains"],
         min_length: schema["minLength"], max_length: schema["maxLength"],
         min_properties: schema["minProperties"], max_properties: schema["maxProperties"],
         dependent_required: schema["dependentRequired"] && Schema.frozen_copy(schema["dependentRequired"])}
      end

      def validate_keywords(schema)
        validate_structure(schema)
        if schema.key?("description") && !schema["description"].is_a?(String)
          raise TypeError, "JSON Schema description must be a String"
        end
        raise TypeError, "JSON Schema pattern must be a String" unless schema.fetch("pattern", "").is_a?(String)
        %w[deprecated uniqueItems].each do |name|
          raise TypeError, "JSON Schema #{name} must be true or false" unless [true, false].include?(schema.fetch(name, false))
        end
        %w[minimum maximum exclusiveMinimum exclusiveMaximum multipleOf].each do |name|
          next unless schema.key?(name)

          value = schema[name]
          unless value.is_a?(Numeric) && (!value.respond_to?(:finite?) || value.finite?)
            raise TypeError, "JSON Schema #{name} must be a finite Numeric"
          end
        end
        raise ArgumentError, "JSON Schema multipleOf must be positive" unless schema.fetch("multipleOf", 1).positive?
        %w[minItems maxItems minLength maxLength minProperties maxProperties minContains maxContains].each do |name|
          next unless schema.key?(name)

          raise TypeError, "JSON Schema #{name} must be a nonnegative Integer" unless schema[name].is_a?(Integer) && schema[name] >= 0
        end
      end

      def validate_structure(schema)
        %w[properties patternProperties dependentRequired].each do |name|
          value = schema.fetch(name, {})
          raise TypeError, "JSON Schema #{name} must be a Hash" unless value.is_a?(Hash)
          raise TypeError, "JSON Schema property names must be Strings" unless value.keys.all? { |key| key.is_a?(String) }
        end
        [schema.fetch("required", []), *schema.fetch("dependentRequired", {}).values].each do |names|
          raise TypeError, "JSON Schema required must be an Array" unless names.is_a?(Array)
          raise TypeError, "JSON Schema property names must be Strings" unless names.all? { |name| name.is_a?(String) }
        end
        %w[enum allOf anyOf oneOf prefixItems].each do |name|
          unless !schema.key?(name) || schema[name].is_a?(Array) && !schema[name].empty?
            raise TypeError, "JSON Schema #{name} must be a nonempty Array"
          end
        end
        items = @strict ? [Hash, Array, TrueClass, FalseClass] : [Hash]
        if schema.key?("items") && items.none? { |type| schema["items"].is_a?(type) }
          raise TypeError, "JSON Schema items must be a Hash#{", an Array, or a boolean" if @strict}"
        end
        unless [true, false].include?(schema.fetch("additionalProperties", true)) || schema["additionalProperties"].is_a?(Hash)
          raise TypeError, "JSON Schema additionalProperties must be true, false, or a Hash"
        end
      end

      # JSON Schema patterns are unanchored ECMA-262 expressions, where ^ and $
      # match at the ends of the string rather than at line breaks.
      def regexp(source)
        translated = source.gsub(/\\.|\[(?:\\.|[^\]\\])*\]|[\^$]/m) { |part| {"^" => "\\A", "$" => "\\z"}.fetch(part, part) }
        Regexp.respond_to?(:timeout) ? Regexp.new(translated, timeout: PATTERN_SECONDS) : Regexp.new(translated)
      rescue RegexpError => error
        raise ArgumentError, "Unsupported JSON Schema pattern #{source.inspect}: #{error.message}"
      end

      def reference(pointer)
        raise ArgumentError, "Only local JSON Schema references are supported" unless pointer.is_a?(String) && pointer.start_with?("#")

        decoded = pointer.delete_prefix("#").gsub(/(?:%\h\h)+/) { |bytes| [bytes.delete("%")].pack("H*").force_encoding(Encoding::UTF_8) }
        first, *tokens = decoded.split("/", -1)
        raise KeyError, "not a JSON Pointer" unless first.to_s.empty?

        tokens.reduce(@root) do |value, token|
          case value
          when Hash then value.fetch(token.gsub("~1", "/").gsub("~0", "~"))
          when Array then value.fetch(Integer(token, 10))
          else raise KeyError, "no such entry"
          end
        end
      rescue IndexError
        raise ArgumentError, "Unknown JSON Schema reference #{pointer.inspect}"
      end
    end
    private_constant :JsonCompiler
  end
end
