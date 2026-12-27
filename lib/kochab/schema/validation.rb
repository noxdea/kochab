# frozen_string_literal: true

module Kochab
  class Schema
    def validate(document)
      raise TypeError, "document must be a Kochab::Document" unless document.is_a?(Document)

      diagnostics = []
      validate_rule(@root, document.value, [], document, diagnostics)
      diagnostics
    end

    private

    # Returns the entries that "contains" matched and the applied schemas that accepted the
    # value, each with its own result, from which validate_unevaluated tells what is left.
    def validate_rule(rule, value, path, document, diagnostics, check_required: true)
      unless type_match?(rule.type, value)
        add_diagnostic(diagnostics, document, path, "Expected #{Array(rule.type).join(" or ")}")
        return
      end

      constraints = rule.constraints
      add_diagnostic(diagnostics, document, path, "Must be one of #{constraints[:enum].inspect}") if constraints[:enum] && !constraints[:enum].include?(value)
      add_diagnostic(diagnostics, document, path, "Must be at least #{constraints[:minimum]}") if constraints[:minimum] && value.is_a?(Numeric) && value < constraints[:minimum]
      add_diagnostic(diagnostics, document, path, "Must be at most #{constraints[:maximum]}") if constraints[:maximum] && value.is_a?(Numeric) && value > constraints[:maximum]
      add_diagnostic(diagnostics, document, path, "Must be greater than #{constraints[:exclusive_minimum]}") if constraints[:exclusive_minimum] && value.is_a?(Numeric) && value <= constraints[:exclusive_minimum]
      add_diagnostic(diagnostics, document, path, "Must be less than #{constraints[:exclusive_maximum]}") if constraints[:exclusive_maximum] && value.is_a?(Numeric) && value >= constraints[:exclusive_maximum]
      add_size_diagnostics(diagnostics, document, path, value, constraints)
      matches = validate_content(constraints, value, path, document, diagnostics)
      accepted = validate_applied(constraints, value, path, document, diagnostics) if check_required
      validate_container(rule, value, path, document, diagnostics, check_required: check_required)
      validate_unevaluated(rule, value, path, document, diagnostics, matches, accepted) if check_required
      [matches, accepted] if matches || accepted
    end

    def validate_container(rule, value, path, document, diagnostics, check_required: true)
      type = matching_type(rule.type, value)
      type = Schema.type_of(value) if type == :any && rule.constraints[:strict]
      if type == :array
        value.each_with_index do |entry, index|
          item = rule.element(index)
          validate_rule(item, entry, path + [index], document, diagnostics, check_required: check_required) if item
        end
      elsif type == :map
        value.each do |key, entry|
          if key.is_a?(String)
            validate_rule(rule.item, entry, path + [key], document, diagnostics, check_required: check_required) if rule.item
          else
            add_diagnostic(diagnostics, document, path + [key], "Map keys must be Strings")
          end
        end
      elsif type == :object
        validate_object(rule, value, path, document, diagnostics, check_required: check_required)
      end
    end

    def add_size_diagnostics(diagnostics, document, path, value, constraints)
      return unless value.respond_to?(:length)

      minimum = value.is_a?(String) ? constraints[:min_length] : constraints[value.is_a?(Array) ? :min_items : :min_properties]
      maximum = value.is_a?(String) ? constraints[:max_length] : constraints[value.is_a?(Array) ? :max_items : :max_properties]
      add_diagnostic(diagnostics, document, path, "Must contain at least #{minimum} entries") if minimum && value.length < minimum
      add_diagnostic(diagnostics, document, path, "Must contain at most #{maximum} entries") if maximum && value.length > maximum
    end

    def validate_object(rule, value, path, document, diagnostics, check_required: true)
      rule.required.each do |name|
        add_diagnostic(diagnostics, document, path + [name], "Required value is missing", path) unless value.key?(name)
      end if check_required
      value.each do |name, entry|
        rules = rule.members(name)
        add_diagnostic(diagnostics, document, path + [name], "Unknown field") if rules.empty? && !rule.additional
        rules.each { |child| validate_rule(child, entry, path + [name], document, diagnostics, check_required: check_required) }
      end
    end

    def validate_content(constraints, value, path, document, diagnostics)
      report = ->(message) { add_diagnostic(diagnostics, document, path, message) }
      report.call("Must be #{constraints[:const].first.inspect}") if constraints[:const] && !constraints[:const].include?(value)
      case value
      when String
        pattern = constraints[:pattern]
        report.call("Must match #{constraints[:pattern_source].inspect}") if pattern && !Schema.match?(pattern, value)
      when Numeric
        multiple = constraints[:multiple_of]
        report.call("Must be a multiple of #{multiple}") if multiple && !multiple_of?(value, multiple)
      when Array
        report.call("Must not contain duplicate entries") if constraints[:unique_items] && value.uniq { |entry| canonical(entry) }.length < value.length
        return validate_contains(constraints, value, report) if constraints[:contains]
      when Hash
        validate_names(constraints, value, path, document, diagnostics)
      end
      nil
    end

    def validate_contains(constraints, value, report)
      matches = value.each_index.select { |index| valid_value?(constraints[:contains], value[index]) }
      count = matches.length
      minimum = constraints[:min_contains] || 1
      maximum = constraints[:max_contains]
      report.call("Must contain at least #{minimum} matching entries") if count < minimum
      report.call("Must contain at most #{maximum} matching entries") if maximum && count > maximum
      matches
    end

    def validate_names(constraints, value, path, document, diagnostics)
      constraints[:dependent_required]&.each do |name, dependents|
        next unless value.key?(name)

        (dependents - value.keys).each do |missing|
          add_diagnostic(diagnostics, document, path + [missing], "Required value is missing", path)
        end
      end
      return unless constraints[:property_names]

      value.each_key do |name|
        problems = []
        validate_rule(constraints[:property_names], name, [], nil, problems)
        next if problems.empty?

        name_path = path + [name]
        diagnostics << Diagnostic.new(path: name_path.freeze, range: document&.key_range_of(name_path),
          severity: :error, message: "Invalid property name: #{problems.first.message}")
      end
    end

    # Schemas that apply to the value itself: allOf, anyOf, oneOf, not, and if.
    def validate_applied(constraints, value, path, document, diagnostics)
      return if constraints.empty?

      accepted = []
      problems = lambda do |rule|
        found = []
        result = validate_rule(rule, value, path, document, found)
        accepted << [rule, *result] if found.empty?
        found
      end
      constraints[:all_of]&.each { |rule| diagnostics.concat(problems.call(rule)) }
      if constraints[:any_of]
        alternatives = constraints[:any_of].map(&problems)
        report_alternatives(alternatives, path, document, diagnostics) if alternatives.none?(&:empty?)
      end
      if constraints[:one_of]
        alternatives = constraints[:one_of].map(&problems)
        case alternatives.count(&:empty?)
        when 0 then report_alternatives(alternatives, path, document, diagnostics)
        when 1 then nil
        else add_diagnostic(diagnostics, document, path, "Must match only one of the allowed schemas")
        end
      end
      add_diagnostic(diagnostics, document, path, "Value is not allowed") if constraints[:not] && valid_value?(constraints[:not], value)
      if constraints[:if]
        branch = constraints[problems.call(constraints[:if]).empty? ? :then : :else]
        diagnostics.concat(problems.call(branch)) if branch
      end
      accepted unless accepted.empty?
    end

    # Entries that neither the schema nor those applied to the same value look at.
    def validate_unevaluated(rule, value, path, document, diagnostics, matches, accepted)
      keyword = value.is_a?(Hash) ? :unevaluated_properties : :unevaluated_items
      return unless rule.constraints.key?(keyword) && (value.is_a?(Hash) || value.is_a?(Array))

      rest = rule.constraints[keyword]
      parts = value.is_a?(Hash) ? value.keys : value.each_index.to_a
      (parts - evaluated(rule, value, parts, keyword, matches, accepted)).each do |part|
        next validate_rule(rest, value[part], path + [part], document, diagnostics) if rest

        add_diagnostic(diagnostics, document, path + [part], value.is_a?(Hash) ? "Unknown field" : "Unexpected entry")
      end
    end

    def evaluated(rule, value, parts, keyword, matches = nil, accepted = nil)
      own = if value.is_a?(Hash)
        rule.constraints[:covers_properties] ? parts : parts.reject { |name| rule.members(name).empty? }
      else
        rule.item ? parts : parts.first(rule.prefix.length) | matches.to_a
      end
      accepted.to_a.reduce(own) do |all, (applied, *result)|
        applied.constraints.key?(keyword) ? parts : all | evaluated(applied, value, parts, keyword, *result)
      end
    end

    # When a single alternative accepts the value itself and only rejects
    # something inside it, its own diagnostics say more than a summary.
    def report_alternatives(alternatives, path, document, diagnostics)
      nested = alternatives.select { |problems| problems.none? { |problem| problem.path == path } }
      return diagnostics.concat(nested.first) if nested.one?

      add_diagnostic(diagnostics, document, path, "Must match one of the allowed schemas")
    end

    # Decimal notation, not binary floats, decides whether 0.3 is a multiple of 0.1.
    def multiple_of?(value, multiple)
      return false if value.respond_to?(:finite?) && !value.finite?

      (Rational(value.to_s) % Rational(multiple.to_s)).zero?
    end

    # JSON does not distinguish 1 from 1.0, but Array#uniq does.
    def canonical(value)
      case value
      when Float then value.finite? && value == value.floor ? value.to_i : value
      when Array then value.map { |entry| canonical(entry) }
      when Hash then value.transform_values { |entry| canonical(entry) }
      else value
      end
    end

    def add_diagnostic(diagnostics, document, path, message, range_path = path)
      range = document && (document.range_of(range_path) || document.range_of(range_path[0...-1]))
      diagnostics << Diagnostic.new(path: path.freeze, range: range, severity: :error, message: message)
    end

    def type_match?(type, value)
      return type.any? { |entry| type_match?(entry, value) } if type.is_a?(Array)

      case type
      when :any then true
      when :null then value.nil?
      when :boolean then value.equal?(true) || value.equal?(false)
      when :integer then value.is_a?(Integer)
      when :number then value.is_a?(Numeric) && (!value.respond_to?(:finite?) || value.finite?)
      when :string then value.is_a?(String)
      when :array then value.is_a?(Array)
      when :object, :map then value.is_a?(Hash)
      else false
      end
    end

    def matching_type(type, value)
      type.is_a?(Array) ? type.find { |entry| type_match?(entry, value) } : type
    end
  end
end
