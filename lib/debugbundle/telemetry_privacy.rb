# frozen_string_literal: true

require 'json'
require 'uri'

module DebugBundle
  # Mandatory bounded policy for application data; protocol-owned identifiers stay outside this projection.
  module TelemetryPrivacy
    REDACTED = '[REDACTED]'
    MAX_BYTES = 262_144
    MAX_CUSTOM_FIELDS = 128
    MAX_CUSTOM_FIELD_LENGTH = 64
    EMPTY_ARRAY = [].freeze
    EMPTY_HASH = {}.freeze
    FIELDS = %w[
      password secret token api_key apikey access_token refresh_token private_key reference_key passwd
      card_number credit_card cvv cvc pin expiry phone bearer session_id otp
      verification_code authorization cookie ssn client_secret x_api_key set_cookie
      proxy_authorization accessToken refreshToken privateKey referenceKey clientSecret
    ].freeze
    ASSIGNMENT_VALUE_PATTERN = '(?:"[^"]*"|\'[^\']*\'|[^\s&,;]+)'
    DEFAULT_ASSIGNMENT_PATTERN = Regexp.new(
      "\\b(#{FIELDS.map { |field| Regexp.escape(field) }.join('|')})\\b([\"']?\\s*[:=]\\s*)#{ASSIGNMENT_VALUE_PATTERN}",
      Regexp::IGNORECASE
    )

    module_function

    def protect(value, additional_fields: EMPTY_ARRAY, exact_fields: EMPTY_ARRAY)
      validate_custom_fields!(additional_fields, exact_fields)

      trimmed_exact = exact_fields.empty? ? EMPTY_ARRAY : exact_fields.map(&:strip)
      exact_map = if trimmed_exact.empty?
                    EMPTY_HASH
                  else
                    trimmed_exact.to_h { |field| [field.downcase(:ascii), true] }
                  end
      work = { nodes: 0, bytes: 0, seen: {}.compare_by_identity, key_policy: {}, safe_text: {},
               fields: if additional_fields.empty?
                         CANONICAL_FIELDS
                       else
                         CANONICAL_FIELDS + additional_fields.map { |field| canonical(field) }
                       end,
               exact_fields: exact_map,
               assignment_pattern: assignment_pattern(additional_fields),
               exact_assignment_pattern: exact_assignment_pattern(trimmed_exact) }
      result = visit(value, work, 0, true)
      raise ArgumentError, 'budget_exceeded' if JSON.generate(result).bytesize > MAX_BYTES

      result
    rescue JSON::GeneratorError, Encoding::InvalidByteSequenceError
      raise ArgumentError, 'unsafe_input'
    end

    def safe_event_identity?(event, additional_fields: EMPTY_ARRAY, exact_fields: EMPTY_ARRAY)
      validate_custom_fields!(additional_fields, exact_fields)
      correlation = event['correlation'] || EMPTY_HASH
      return false unless correlation.is_a?(Hash) && correlation.size <= 8

      values = event.values_at('schema_version', 'sdk_name', 'sdk_version') + correlation.values
      values.all? do |value|
        value.nil? || (value.is_a?(String) &&
          protect(value, additional_fields: additional_fields, exact_fields: exact_fields) == value)
      end
    rescue ArgumentError
      false
    end

    def validate_custom_fields!(additional_fields, exact_fields)
      unless additional_fields.is_a?(Array) && exact_fields.is_a?(Array) &&
             additional_fields.length + exact_fields.length <= MAX_CUSTOM_FIELDS
        raise ArgumentError, 'unsafe_input'
      end

      return if valid_custom_field_list?(additional_fields) && valid_custom_field_list?(exact_fields)

      raise ArgumentError, 'unsafe_input'
    end

    def valid_custom_field_list?(fields)
      fields.all? do |field|
        field.is_a?(String) && field.valid_encoding? &&
          field.length.between?(1, MAX_CUSTOM_FIELD_LENGTH) && !field.strip.empty?
      end
    end

    def canonical(value)
      value.downcase.gsub(/[^a-z0-9]/, '')
    end

    # Mandatory terms are immutable policy. Reuse their normalised form while
    # each projection still owns its counters, seen set and configured keys.
    CANONICAL_FIELDS = FIELDS.map { |field| canonical(field).freeze }.freeze

    def assignment_pattern(additional_fields)
      return DEFAULT_ASSIGNMENT_PATTERN if additional_fields.empty?

      terms = (FIELDS + additional_fields.map(&:strip)).map { |field| Regexp.escape(field) }.join('|')
      Regexp.new("\\b(#{terms})\\b([\"']?\\s*[:=]\\s*)#{ASSIGNMENT_VALUE_PATTERN}", Regexp::IGNORECASE)
    end

    def exact_assignment_pattern(exact_fields)
      return nil if exact_fields.empty?

      terms = exact_fields.sort_by { |field| -field.length }.map { |field| Regexp.escape(field) }.join('|')
      Regexp.new(
        "(?<![A-Za-z0-9_-])(#{terms})(?![A-Za-z0-9_-])([\"']?\\s*[:=]\\s*)#{ASSIGNMENT_VALUE_PATTERN}",
        Regexp::IGNORECASE
      )
    end

    def sensitive_key?(key, fields)
      segments = key.gsub(/([a-z0-9])([A-Z])/, '\\1_\\2').downcase.split(/[^a-z0-9]+/)
      segments.each_index.any? do |start|
        combined = +''
        segments.drop(start).any? do |segment|
          combined << segment
          fields.include?(combined)
        end
      end
    end

    def exact_sensitive_key?(key, exact_fields)
      !exact_fields.empty? && exact_fields.key?(key.strip.downcase(:ascii))
    end

    def key_policy(name, work)
      cached = work[:key_policy][name]
      return cached if cached

      policy = if scrub_text(name, work) != name
                 :omit
               elsif sensitive_key?(name, work[:fields]) || exact_sensitive_key?(name, work[:exact_fields])
                 :redact
               else
                 :retain
               end
      # Stack frames repeat the same keys. Cache decisions only in this bounded
      # projection; values, byte accounting and later policies remain independent.
      work[:key_policy][name] = policy if work[:key_policy].size < 256
      policy
    end

    def visit(value, work, depth, structured)
      work[:nodes] += 1
      raise ArgumentError, 'budget_exceeded' if work[:nodes] > 4096
      return REDACTED if depth > 16

      case value
      when String then string(value, work, structured)
      when Hash, Array then collection(value, work, depth, structured)
      when NilClass, TrueClass, FalseClass, Integer then value
      when Float
        raise ArgumentError, 'unsafe_input' unless value.finite?

        value
      else
        raise ArgumentError, 'unsafe_input'
      end
    end

    def collection(value, work, depth, structured)
      marked = false
      return '[Circular]' if work[:seen].key?(value)
      return REDACTED if value.length > 256

      work[:seen][value] = true
      marked = true
      if value.is_a?(Array)
        value.map { |item| visit(item, work, depth + 1, structured) }
      else
        value.each_with_object({}) do |(key, nested), result|
          raise ArgumentError, 'unsafe_input' unless key.is_a?(String) || key.is_a?(Symbol)

          name = key.to_s
          next if name.bytesize > 128

          count_bytes(work, name)
          policy = key_policy(name, work)
          next if policy == :omit

          result[name] = policy == :redact ? REDACTED : visit(nested, work, depth + 1, structured)
        end
      end
    ensure
      work[:seen].delete(value) if marked
    end

    def count_bytes(work, value)
      work[:bytes] += value.bytesize
      raise ArgumentError, 'budget_exceeded' if work[:bytes] > MAX_BYTES
    end

    def string(value, work, structured)
      raise ArgumentError, 'unsafe_input' unless value.valid_encoding?
      return REDACTED if value.bytesize > 16_384

      count_bytes(work, value)
      if structured && value.start_with?('{', '[')
        begin
          nested = JSON.parse(value, max_nesting: 17)
          return JSON.generate(visit(nested, work, 0, false)) if nested.is_a?(Hash) || nested.is_a?(Array)
        rescue JSON::ParserError
          # Malformed structured content with a credential label is withheld below.
        end
      end
      result = scrub_value_text(value, work)
      return REDACTED if result == value && value.start_with?('{', '[') &&
                         /(?:password|token|secret|authorization|cookie)["']?\s*[:=]/i.match?(value)

      result
    end

    def scrub_value_text(value, work)
      # Only short, unchanged scalar text is reusable. Structured containers and
      # redacted values always take the full path; every return owns its string.
      cacheable = value.bytesize <= 128 && !value.start_with?('{', '[')
      cached = work[:safe_text][value] if cacheable
      return cached.dup if cached

      result = scrub_text(value, work)
      work[:safe_text][value] = result.dup.freeze if cacheable && result == value && work[:safe_text].size < 256
      result
    end

    def valid_card?(candidate)
      digits = candidate.delete(' -')
      return false unless digits.length.between?(13, 19) && digits.chars.uniq.length > 1

      digits.reverse.chars.each_with_index.sum do |char, index|
        number = char.to_i * (index.odd? ? 2 : 1)
        number > 9 ? number - 9 : number
      end.modulo(10).zero?
    end

    def scrub_text(value, work, scan_urls: true)
      return REDACTED if /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/i.match?(value) &&
                         !/-----END (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/i.match?(value)

      result = value
      if /(?:password|token|secret|authorization|cookie)%3[ad]/i.match?(result)
        result = URI.decode_www_form_component(result)
      end
      pem = /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----[\s\S]*?-----END (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/i
      result = result.gsub(pem, REDACTED)
      result = result.gsub(/\b(Authorization|Proxy-Authorization|Cookie|Set-Cookie)\s*:\s*[^\r\n]*/i, '\\1: [REDACTED]')
      result = result.gsub(%r{\b(Bearer|Basic)\s+[A-Za-z0-9._~+/-]{6,}}i, '\\1 [REDACTED]')
      result = result.gsub(/\bdbundle_(?:proj|mem|sec|probe|agent|invite|org_invite|org_transfer)_[A-Za-z0-9_-]+\b/,
                           REDACTED)
      result = result.gsub(work[:assignment_pattern], '\\1\\2[REDACTED]')
      if (exact_pattern = work[:exact_assignment_pattern])
        result = result.gsub(exact_pattern, '\\1\\2[REDACTED]')
      end
      result = result.gsub(/(?<![A-Za-z0-9_-])(?:[0-9][ -]?){12,18}[0-9](?![A-Za-z0-9_-])/) do |candidate|
        valid_card?(candidate) ? REDACTED : candidate
      end
      return result unless scan_urls

      result.gsub(%r{\bhttps?://[^\s<>"']+}i) do |candidate|
        raw = candidate.sub(/[).,;]+\z/, '')
        scrub_url(raw, work) + candidate.delete_prefix(raw)
      end
    rescue URI::InvalidURIError, ArgumentError
      REDACTED
    end

    def scrub_url(raw, work)
      uri = URI.parse(raw)
      return REDACTED unless uri.host

      if uri.userinfo
        uri.user = 'REDACTED'
        uri.password = nil
      end
      uri.path = '/' if uri.path.empty?
      if uri.query
        uri.query = URI.encode_www_form(URI.decode_www_form(uri.query).filter_map do |key, value|
          next if key.bytesize > 128 || scrub_text(key, work, scan_urls: false) != key

          unsafe = sensitive_key?(key, work[:fields]) || exact_sensitive_key?(key, work[:exact_fields]) ||
                   scrub_text(value, work, scan_urls: false) != value
          [key, unsafe ? REDACTED : value]
        end)
      end
      uri.fragment = nil
      uri.to_s
    rescue URI::InvalidURIError
      REDACTED
    end
  end
end
