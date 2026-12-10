# frozen_string_literal: true

require 'test_helper'

class PushTest < Minitest::Test
  include TestHelper

  SDK = WebTranslateIt::SDK
  CONTENT_URL = "#{BASE}/projects/1/files/2/locales/fr/content".freeze

  def test_200_means_unchanged
    stub_request(:put, CONTENT_URL).to_return(json(200, import_body(unchanged: true)))

    result = @client.push(1, 2, 'fr', "a: b\n")

    assert_predicate result, :unchanged?
    assert_equal :unchanged, result.status
    assert_not_requested :get, %r{/imports/}
  end

  def test_sends_raw_bytes_as_octet_stream_with_options
    stub = stub_request(:put, CONTENT_URL)
           .with(body: "caf\xC3\xA9".b, headers: { 'Content-Type' => 'application/octet-stream', 'If-Match' => '"abc"' },
                 query: { 'merge' => 'true', 'minor_changes' => 'true' })
           .to_return(json(200, import_body))

    @client.push(1, 2, 'fr', 'café', merge: true, minor_changes: true, if_match: '"abc"')

    assert_requested stub
  end

  def test_reads_a_pathname_from_disk
    Dir.mktmpdir do |dir|
      path = Pathname(dir).join('en.yml')
      path.binwrite("en: {}\n")
      stub = stub_request(:put, CONTENT_URL).with(body: "en: {}\n").to_return(json(200, import_body))

      @client.push(1, 2, 'fr', path)

      assert_requested stub
    end
  end

  def test_rejects_unknown_options
    assert_raises(ArgumentError) { @client.push(1, 2, 'fr', 'x', mege: true) }
  end

  def test_202_waits_for_the_import
    stub_request(:put, CONTENT_URL).to_return(json(202, import_body(status: 'queued')))
    stub_request(:get, "#{BASE}/projects/1/imports/7").to_return(
      json(200, import_body(status: 'processing')), json(200, import_body(status: 'succeeded'))
    )

    result = @client.push(1, 2, 'fr', 'x')

    assert_equal :imported, result.status
    assert_equal 'succeeded', result.import.status
  end

  def test_202_failed_import_raises
    stub_request(:put, CONTENT_URL).to_return(json(202, import_body(status: 'queued')))
    stub_request(:get, "#{BASE}/projects/1/imports/7").to_return(json(200, import_body(status: 'failed')))

    assert_raises(SDK::ImportFailedError) { @client.push(1, 2, 'fr', 'x') }
  end

  def test_202_without_wait_returns_the_queued_import
    stub_request(:put, CONTENT_URL).to_return(json(202, import_body(status: 'queued')))

    result = @client.push(1, 2, 'fr', 'x', wait: false)

    assert_equal :queued, result.status
    assert_equal 7, result.import.id
    assert_not_requested :get, %r{/imports/}
  end

  def test_409_import_in_progress_waits_then_retries_once
    busy = error_body('import_in_progress', details: [{ code: 'import_in_progress', message: 'busy', import_id: 99 }])
    stub_request(:put, CONTENT_URL).to_return(json(409, busy), json(200, import_body(unchanged: true)))
    wait = stub_request(:get, "#{BASE}/projects/1/imports/99").to_return(json(200, import_body(id: 99)))

    result = @client.push(1, 2, 'fr', 'x')

    assert_equal :unchanged, result.status
    assert_requested wait
    assert_requested :put, CONTENT_URL, times: 2
  end

  def test_409_twice_raises_instead_of_looping
    busy = error_body('import_in_progress', details: [{ code: 'import_in_progress', message: 'busy', import_id: 99 }])
    stub_request(:put, CONTENT_URL).to_return(json(409, busy))
    stub_request(:get, "#{BASE}/projects/1/imports/99").to_return(json(200, import_body(id: 99)))

    assert_raises(SDK::ConflictError) { @client.push(1, 2, 'fr', 'x') }
    assert_requested :put, CONTENT_URL, times: 2
  end

  def test_412_is_not_retried
    stub_request(:put, CONTENT_URL).to_return(json(412, error_body('precondition_failed')))

    assert_raises(SDK::ConflictError) { @client.push(1, 2, 'fr', 'x', if_match: '"old"') }
    assert_requested :put, CONTENT_URL, times: 1
  end

  def test_push_many_reports_each_file_and_keeps_going
    stub_request(:put, "#{BASE}/projects/1/files/2/locales/fr/content").to_return(json(200, import_body))
    stub_request(:put, "#{BASE}/projects/1/files/3/locales/fr/content").to_return(json(404, error_body('not_found')))
    events = []

    results = @client.push_many(1, [{ file_id: 2, locale_code: 'fr', source: 'a' },
                                    { file_id: 3, locale_code: 'fr', source: 'b' }]) { |r| events << r.status }

    assert_equal %i[unchanged failed], results.map(&:status)
    assert_equal events, results.map(&:status)
    assert_instance_of SDK::NotFoundError, results.last.error
  end

  def test_push_many_raises_authentication_errors
    stub_request(:put, CONTENT_URL).to_return(json(401, error_body('invalid_token')))

    assert_raises(SDK::AuthenticationError) { @client.push_many(1, [{ file_id: 2, locale_code: 'fr', source: 'a' }]) }
  end
end
