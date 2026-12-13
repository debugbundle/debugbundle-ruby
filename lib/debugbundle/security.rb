# frozen_string_literal: true

require 'openssl'
require 'json'
require 'time'
require 'securerandom'

module DebugBundle
  # Return a one-item request body to a trusted server queue.
  class Security
    ID = /\A[A-Za-z0-9_.:-]{1,128}\z/
    ADMIN_ACTIONS = %w[data_export role_change api_key_create].freeze
    FRAMEWORK_ACTIONS = %w[sign_in_failed access_denied account_locked csrf_rejected].freeze

    def initialize(key = nil, version = nil, tenant = nil)
      @ready = false
      if key.nil? && version.nil? && tenant.nil?
        @ready = true
        return
      end
      return unless key.is_a?(String) && key.ascii_only? && /\A[a-f0-9]{64}\z/.match?(key)
      return unless version.is_a?(Integer) && version.between?(1, 65_535)
      return unless tenant.is_a?(String) && tenant.ascii_only? && ID.match?(tenant)

      @tenant = tenant.dup.freeze
      @version = version
      @key = [key].pack('H*')
      @ready = true
    end

    def inspect
      '#<DebugBundle::Security>'
    end

    def sign_in_failed(account_ref = nil)
      body('auth.sign_in_failed', 'account', account_ref)
    end

    def access_denied(actor_ref, action)
      body('admin.action_denied', 'actor', actor_ref, action)
    end

    def framework_decision(action)
      body('framework.decision', 'framework', nil, action)
    end

    def credential_revoked_use(credential_ref)
      body('auth.revoked_credential_presented', 'credential', credential_ref)
    end

    private

    def body(name, purpose, id, action = nil)
      return unless @ready
      return unless (id.nil? && %w[account framework].include?(purpose)) || (id.is_a?(String) && ID.match?(id) && @key)

      # Serialize only SDK-owned strings, even if a caller mutates its argument.
      if %w[actor framework].include?(purpose)
        return unless action.is_a?(String)

        actions = purpose == 'actor' ? ADMIN_ACTIONS : FRAMEWORK_ACTIONS
        action = actions.find { |value| value.eql?(action) }
        return unless action
      end

      event = { schema_version: 1, name: name, event_id: SecureRandom.uuid, occurred_at: Time.now.utc.iso8601(3) }
      event[:action] = action if action
      if id
        data = ['debugbundle.security.v1', @version, purpose, @tenant, id].join("\0")
        event["#{purpose}_ref"] = { key_version: @version, digest: OpenSSL::HMAC.hexdigest('SHA256', @key, data) }
      end
      JSON.generate(events: [event])
    rescue StandardError
      nil
    end
  end
end
