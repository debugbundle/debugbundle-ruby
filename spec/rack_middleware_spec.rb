# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'json'
require 'openssl'

RSpec.describe DebugBundle::Rack::Middleware do
  it 'owns request evidence and recovery correlation only for the active Rack call' do
    events = []
    transport = lambda do |request|
      events.concat(request[:events])
      DebugBundle::Transport::Result.new(status_code: 202)
    end
    proof = { 'version' => 1, 'features' => DebugBundle::EvidenceWire::FEATURES }
    sdk = DebugBundle::Client.new(project_token: 'synthetic', transport: transport, batch_size: 1000,
                                  evidence_capabilities: proof,
                                  capture_recovery_observations: true)
    failure = SecureRandom.uuid
    app = lambda do |_env|
      sdk.capture_exception(RuntimeError.new('inside'), context: { failure_ref: failure })
      sdk.capture_recovery(failure_ref: failure, attempt_id: SecureRandom.uuid, state: 'recovery_observed')
      [200, {}, ['ok']]
    end
    result = described_class.new(app, client: sdk).call(
      'REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/test', 'HTTP_X_DEBUGBUNDLE_TRACE_ID' => 'rack-trace'
    )
    expect(result).to eq([200, {}, ['ok']])
    sdk.flush
    expect(events.map { |event| event['event_type'] }).to eq(%w[backend_exception diagnostic_context])
    expect(events.first['payload']['execution']['kind']).to eq('request')
    expect(events.map { |event| event['correlation']['trace_id'] }).to eq(%w[rack-trace rack-trace])
    expect(events.last['payload']['scope']).to eq(events.first['context']['evidence_reference']['scope'])
    sdk.capture_exception(RuntimeError.new('outside'))
    sdk.flush
    expect(events.last['payload']).not_to have_key('execution')
    expect(events.last['correlation']['trace_id']).to be_nil
  ensure
    sdk&.close
  end

  let(:transport_events) { [] }
  let(:client) do
    transport = Class.new do
      define_method(:initialize) do |transport_events|
        @transport_events = transport_events
      end

      define_method(:call) do |request|
        @transport_events << request
        DebugBundle::Transport::Result.new(status_code: 202)
      end
    end.new(transport_events)

    config_fetcher = lambda do |_etag|
      {
        status_code: 200,
        etag: 'rack-etag',
        body: {
          capture_policy: {
            preset: 'balanced',
            capture_logs: 'warning',
            capture_request_events: 'all',
            capture_breadcrumbs: 'exception_only',
            capture_probe_events: 'buffer_only',
            immediate_client_error_statuses: []
          }
        }
      }
    end

    sdk = DebugBundle::Client.new(
      project_token: 'dbundle_proj_test',
      service: 'checkout-api',
      transport: transport,
      config_fetcher: config_fetcher
    )
    sdk.refresh_remote_config!
    sdk
  end

  it 'captures request metadata and preserves the response' do
    app = lambda do |_env|
      [201, { 'Content-Type' => 'application/json', 'Set-Cookie' => 'secret' }, ['ok']]
    end

    middleware = described_class.new(app, client: client)
    status, headers, body = middleware.call(
      'REQUEST_METHOD' => 'POST',
      'PATH_INFO' => '/checkout',
      'QUERY_STRING' => 'cart_id=123;cart_id=456',
      'HTTP_X_REQUEST_ID' => 'req-1',
      'HTTP_X_DEBUGBUNDLE_TRACE_ID' => 'trace-1',
      'HTTP_AUTHORIZATION' => 'Bearer secret',
      'HTTP_USER_AGENT' => 'RSpec'
    )

    client.flush
    event = transport_events.fetch(0).fetch(:events).fetch(0)

    expect(status).to eq(201)
    expect(headers).to include('Content-Type' => 'application/json')
    expect(body).to eq(['ok'])
    expect(event.fetch('event_type')).to eq('request_event')
    expect(event.fetch('correlation')).to include('request_id' => 'req-1', 'trace_id' => 'trace-1')
    expect(event.fetch('payload').fetch('headers')).to include('user-agent' => 'RSpec')
    expect(event.fetch('payload').fetch('query')).to include('cart_id' => %w[123 456])
    expect(event.fetch('payload').fetch('headers')).not_to have_key('authorization')
    expect(event.fetch('payload').fetch('response_headers')).to include('content-type' => 'application/json')
    expect(event.fetch('payload').fetch('response_headers')).not_to have_key('set-cookie')
  end

  it 'keeps requests running when query metadata is oversized or malformed' do
    middleware = described_class.new(->(_env) { [204, {}, []] }, client: client)

    ["token=#{'x' * 20_000}", 'token=%ZZ'].each do |query|
      status, = middleware.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/health', 'QUERY_STRING' => query)
      expect(status).to eq(204)
    end
  end

  it 'captures exceptions and re-raises them' do
    app = lambda do |_env|
      raise 'checkout failure'
    end

    middleware = described_class.new(app, client: client)

    expect do
      middleware.call(
        'REQUEST_METHOD' => 'GET',
        'PATH_INFO' => '/checkout',
        'QUERY_STRING' => '',
        'HTTP_X_REQUEST_ID' => 'req-2'
      )
    end.to raise_error(RuntimeError, 'checkout failure')

    client.flush
    event = transport_events.fetch(0).fetch(:events).fetch(0)

    expect(event.fetch('event_type')).to eq('backend_exception')
    expect(event.fetch('payload')).to include('handled' => false)
    expect(event.fetch('correlation')).to include('request_id' => 'req-2')
  end

  it 'activates trigger-token probe shipping for a single request' do
    trigger_key = 'trigger-secret'
    expires_at = (Time.now.utc + 60).iso8601
    payload_json = JSON.generate(
      activation_id: 'probe-1',
      label_pattern: 'checkout.*',
      service: '*',
      environment: '*',
      trigger_expires_at: expires_at
    )
    payload_segment = Base64.urlsafe_encode64(payload_json, padding: false)
    signature = OpenSSL::HMAC.digest('sha256', trigger_key, payload_segment)
    token = "dbundle_probe_#{payload_segment}.#{Base64.urlsafe_encode64(signature, padding: false)}"

    transport = Class.new do
      define_method(:initialize) do |transport_events|
        @transport_events = transport_events
      end

      define_method(:call) do |request|
        @transport_events << request
        DebugBundle::Transport::Result.new(status_code: 202)
      end
    end.new(transport_events)

    config_fetcher = lambda do |_etag|
      {
        status_code: 200,
        etag: 'rack-trigger-etag',
        body: {
          probes_enabled: true,
          remote_probes_enabled: true,
          trigger_token_key: trigger_key,
          capture_policy: {
            preset: 'balanced',
            capture_logs: 'warning',
            capture_request_events: 'all',
            capture_breadcrumbs: 'exception_only',
            capture_probe_events: 'buffer_only',
            immediate_client_error_statuses: []
          }
        }
      }
    end

    trigger_client = DebugBundle::Client.new(
      project_token: 'dbundle_proj_test',
      service: 'checkout-api',
      transport: transport,
      config_fetcher: config_fetcher
    )
    trigger_client.refresh_remote_config!

    app = lambda do |_env|
      trigger_client.probe('checkout.tax', { region: 'us-east-1' })
      [200, { 'Content-Type' => 'application/json' }, ['ok']]
    end

    middleware = described_class.new(app, client: trigger_client)
    middleware.call(
      'REQUEST_METHOD' => 'GET',
      'PATH_INFO' => '/checkout',
      'QUERY_STRING' => '',
      'HTTP_X_DEBUGBUNDLE_PROBE_TRIGGER' => token,
      'HTTP_X_REQUEST_ID' => 'req-trigger'
    )

    trigger_client.flush
    events = transport_events.fetch(0).fetch(:events)
    probe_event = events.find { |entry| entry.fetch('event_type') == 'probe_event' }

    expect(probe_event).not_to be_nil
    expect(probe_event.fetch('payload')).to include(
      'label' => 'checkout.tax',
      'activation_id' => 'probe-1',
      'probe_label_pattern' => 'checkout.*'
    )
  end

  it 'captures Rails route, controller, and action metadata when present' do
    app = lambda do |_env|
      [422, { 'Content-Type' => 'application/json' }, ['invalid']]
    end

    middleware = described_class.new(app, client: client)
    middleware.call(
      'REQUEST_METHOD' => 'POST',
      'PATH_INFO' => '/patients/123/checkouts',
      'QUERY_STRING' => '',
      'action_dispatch.request_id' => 'req-rails',
      'action_dispatch.route_uri_pattern' => '/patients/:patient_id/checkouts',
      'action_dispatch.request.parameters' => {
        'controller' => 'checkouts',
        'action' => 'create'
      }
    )

    client.flush
    event = transport_events.fetch(0).fetch(:events).fetch(0)
    payload = event.fetch('payload')
    context = event.fetch('context')

    expect(payload).to include(
      'route_template' => '/patients/:patient_id/checkouts'
    )
    expect(context).to include(
      'controller' => 'checkouts',
      'action' => 'create'
    )
  end

  it 'never swallows or replaces the host response when headers.to_h or capture_request raises' do
    broken_headers = Object.new
    broken_headers.define_singleton_method(:to_h) { raise 'headers conversion exploded' }
    app = ->(_env) { [200, broken_headers, ['ok']] }

    middleware = described_class.new(app, client: client)
    status, headers, body = middleware.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/safe')
    expect(status).to eq(200)
    expect(headers).to equal(broken_headers)
    expect(body).to eq(['ok'])

    allow(client).to receive(:capture_request).and_raise(RuntimeError, 'sdk request bug')
    allow(client).to receive(:capture_exception)
    ok_app = ->(_env) { [201, { 'Content-Type' => 'text/plain' }, ['created']] }
    status, headers, body = described_class.new(ok_app, client: client).call(
      'REQUEST_METHOD' => 'POST', 'PATH_INFO' => '/orders'
    )
    expect([status, headers, body]).to eq([201, { 'Content-Type' => 'text/plain' }, ['created']])
    expect(client).not_to have_received(:capture_exception)
  end

  it 'never swallows or replaces the host exception when capture_exception raises' do
    custom_error_class = Class.new(StandardError)
    app = ->(_env) { raise custom_error_class, 'original application boom' }
    allow(client).to receive(:capture_exception).and_raise(RuntimeError, 'sdk exception bug')

    middleware = described_class.new(app, client: client)
    expect do
      middleware.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/boom')
    end.to raise_error(custom_error_class, 'original application boom')
  end

  it 'skips backend_exception capture for Rails 4xx client exceptions and subclasses while keeping 5xx capture' do
    not_found_class = Class.new(StandardError)
    not_found_subclass = Class.new(not_found_class)
    server_err_class = Class.new(StandardError)
    stub_const('FakeRecordNotFound', not_found_class)
    stub_const('CustomRecordNotFound', not_found_subclass)
    stub_const('FakeServerFailure', server_err_class)
    wrapper_class = Class.new do
      def self.status_code_for_exception(name)
        name == 'FakeRecordNotFound' ? 404 : 500
      end
    end
    stub_const('ActionDispatch::ExceptionWrapper', wrapper_class)

    app = ->(_env) { raise CustomRecordNotFound, 'record not found' }
    middleware = described_class.new(app, client: client)

    expect do
      middleware.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/orders/missing')
    end.to raise_error(CustomRecordNotFound, 'record not found')

    client.flush
    events = transport_events.flat_map { |batch| batch.fetch(:events) }
    expect(events.map { |e| e.fetch('event_type') }).to eq(['request_event'])
    expect(events.first.fetch('payload').fetch('response_status')).to eq(404)

    transport_events.clear
    failing_app = ->(_env) { raise FakeServerFailure, 'db down' }
    failing_mw = described_class.new(failing_app, client: client)
    expect do
      failing_mw.call('REQUEST_METHOD' => 'GET', 'PATH_INFO' => '/orders/fail')
    end.to raise_error(FakeServerFailure, 'db down')

    client.flush
    server_events = transport_events.flat_map { |batch| batch.fetch(:events) }
    expect(server_events.map { |e| e.fetch('event_type') }).to include('backend_exception')
  end
end
