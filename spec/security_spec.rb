# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'server security decisions' do
  it 'rejects custom comparison objects without invoking application code' do
    client = DebugBundle.security('2' * 64, 1, 'acme')
    custom = Class.new do
      def to_str
        'private'
      end

      def ==(_other)
        raise 'comparison side effect'
      end
    end.new

    expect(client.access_denied('actor', custom)).to be_nil
    expect(client.framework_decision(custom)).to be_nil
  end

  it 'derives a private reference and rejects arbitrary actions' do
    client = DebugBundle.security('2' * 64, 1, 'acme')
    expect(client.framework_decision('access_denied')).to include('framework.decision')
    expect(client.framework_decision('unknown')).to be_nil
    body = client.sign_in_failed('opaque-7')
    expect(body).to include('384daec88bf9ab16f35e05ca7b50954529d67e194db4d0cf6458c12c045a0da5')
    expect(body).not_to include('opaque-7')
    expect(client.sign_in_failed).not_to include('account_ref')
    expect(client.access_denied('actor', 'data_export')).to include('actor_ref')
    expect(client.access_denied('actor', 'other')).to be_nil
    expect(client.credential_revoked_use('id')).to include('credential_ref')
    expect(client.sign_in_failed('person@example.org')).to be_nil

    framework_only = DebugBundle.security
    expect(framework_only.framework_decision('csrf_rejected')).to include('framework.decision')
    expect(framework_only.sign_in_failed).not_to include('account_ref')
    expect(framework_only.sign_in_failed('opaque-7')).to be_nil
    expect(framework_only.access_denied('actor', 'data_export')).to be_nil
    expect(DebugBundle.security('2' * 64, 65_536, 'acme').framework_decision('csrf_rejected')).to be_nil
  end
end
