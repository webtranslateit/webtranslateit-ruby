# frozen_string_literal: true

require 'test_helper'
require 'digest'

class OperationsTest < Minitest::Test
  include TestHelper

  SDK = WebTranslateIt::SDK
  CONTENT_URL = "#{BASE}/projects/1/files/2/locales/pt-BR/content".freeze

  def md5(text) = Digest::MD5.hexdigest(text)

  def file_body
    { id: 2, path: 'en.yml', format: 'yml', segment_count: 3, created_at: '2026-12-01T10:00:00Z',
      updated_at: '2026-12-01T10:00:00Z' }
  end

  def created_body(status: 'queued') = { file: file_body, file_import: import_body(id: 9, status: status) }

  # download

  def test_download_returns_bytes_etag_and_checksum
    sum = md5('x')
    stub = stub_request(:get, CONTENT_URL).to_return(status: 200, body: 'x', headers: { 'ETag' => %("#{sum}") })

    result = @client.download(1, 2, 'pt-BR')

    assert_requested stub
    assert_equal :downloaded, result.status
    assert_equal 'x', result.body
    assert_equal %("#{sum}"), result.etag
    assert_equal sum, result.checksum
  end

  def test_download_quotes_a_bare_etag_and_reports_not_modified
    sum = md5('x')
    stub_request(:get, CONTENT_URL).with(headers: { 'If-None-Match' => %("#{sum}") })
                                   .to_return(status: 304, headers: { 'ETag' => %("#{sum}") })

    result = @client.download(1, 2, 'pt-BR', etag: sum)

    assert_equal :not_modified, result.status
    assert_predicate result, :not_modified?
    assert_nil result.body
    assert_equal sum, result.checksum
  end

  def test_download_passes_a_quoted_etag_as_given
    stub = stub_request(:get, CONTENT_URL).with(headers: { 'If-None-Match' => 'W/"abc"' }).to_return(status: 304)

    result = @client.download(1, 2, 'pt-BR', etag: 'W/"abc"')

    assert_requested stub
    assert_equal 'abc', result.checksum
  end

  def test_download_retries_file_not_ready_after_retry_after_and_tells_on_retry
    stub_request(:get, CONTENT_URL).to_return(json(409, error_body('file_not_ready'), 'Retry-After' => '3'),
                                              status: 200, body: 'x')
    retries = []
    client = SDK::Client.new(token: 't', sleeper: ->(s) { @sleeps << s }, on_retry: ->(**kw) { retries << kw })

    assert_equal 'x', client.download(1, 2, 'pt-BR').body
    assert_equal [3.0], @sleeps
    assert_equal([[1, 3.0]], retries.map { |r| [r[:attempt], r[:wait]] })
    assert_instance_of SDK::ConflictError, retries.first[:error]
  end

  def test_download_gives_up_on_file_not_ready_after_five_retries
    stub_request(:get, CONTENT_URL).to_return(json(409, error_body('file_not_ready'), 'Retry-After' => '1'))

    error = assert_raises(SDK::ConflictError) { @client.download(1, 2, 'pt-BR') }

    assert_equal 'file_not_ready', error.code
    assert_equal 5, @sleeps.size
  end

  def test_download_does_not_sleep_above_max_retry_wait
    stub_request(:get, CONTENT_URL).to_return(json(409, error_body('file_not_ready'), 'Retry-After' => '600'))

    assert_raises(SDK::ConflictError) { @client.download(1, 2, 'pt-BR') }
    assert_empty @sleeps
  end

  def test_download_raises_typed_errors
    stub_request(:get, CONTENT_URL).to_return(json(404, error_body('not_found')))

    assert_raises(SDK::NotFoundError) { @client.download(1, 2, 'pt-BR') }
  end

  # create_file

  def test_create_file_sends_raw_bytes_and_waits_for_the_import
    stub = stub_request(:post, "#{BASE}/projects/1/files").with(
      query: { 'path' => 'config/en.yml' }, body: "en: {}\n", headers: { 'Content-Type' => 'application/octet-stream' }
    ).to_return(json(201, created_body))
    stub_request(:get, "#{BASE}/projects/1/imports/9").to_return(json(200, import_body(id: 9, status: 'succeeded')))

    result = @client.create_file(1, 'config/en.yml', "en: {}\n")

    assert_requested stub
    assert_equal 2, result.file.id
    assert_equal 'succeeded', result.import.status
  end

  def test_create_file_without_wait_returns_the_queued_import
    stub_request(:post, "#{BASE}/projects/1/files").with(query: { 'path' => 'a.yml' }).to_return(json(201, created_body))

    result = @client.create_file(1, 'a.yml', 'x', wait: false)

    assert_equal 'queued', result.import.status
    assert_not_requested :get, %r{/imports/}
  end

  def test_create_file_raises_when_the_import_fails
    stub_request(:post, "#{BASE}/projects/1/files").with(query: { 'path' => 'a.yml' }).to_return(json(201, created_body))
    stub_request(:get, "#{BASE}/projects/1/imports/9").to_return(json(200, import_body(id: 9, status: 'failed')))

    assert_raises(SDK::ImportFailedError) { @client.create_file(1, 'a.yml', 'x') }
  end

  def test_create_file_duplicate_is_a_conflict
    stub_request(:post, "#{BASE}/projects/1/files").with(query: { 'path' => 'a.yml' })
                                                   .to_return(json(409, error_body('duplicate_file')))

    error = assert_raises(SDK::ConflictError) { @client.create_file(1, 'a.yml', 'x') }

    assert_equal 'duplicate_file', error.code
  end

  # import_status and wait_for_imports

  def test_import_status_returns_the_import
    stub_request(:get, "#{BASE}/projects/1/imports/7").to_return(json(200, import_body(status: 'processing')))

    assert_equal 'processing', @client.import_status(1, 7).status
  end

  def test_wait_for_imports_polls_round_robin_and_yields_each_finished_import
    answers = { 1 => %w[processing succeeded], 2 => %w[failed], 3 => %w[queued processing succeeded] }
    order = []
    answers.each do |id, statuses|
      replies = statuses.map { |s| ->(_req) { (order << id) && json(200, import_body(id: id, status: s)) } }
      stub_request(:get, "#{BASE}/projects/1/imports/#{id}").to_return(*replies.map { |r| r })
    end
    seen = []

    finished = @client.wait_for_imports(1, [1, 2, 3]) { |i| seen << [i.id, i.status] }

    assert_equal [[2, 'failed'], [1, 'succeeded'], [3, 'succeeded']], seen
    assert_equal seen.map(&:first), finished.map(&:id)
    assert_equal [1, 2, 3, 1, 3, 3], order
  end

  def test_wait_for_imports_never_exceeds_two_requests_per_second
    times = []
    stub_request(:get, %r{/projects/1/imports/\d}).to_return do |_req|
      times << @now
      json(200, import_body(status: times.size < 8 ? 'queued' : 'succeeded'))
    end

    @client.wait_for_imports(1, [1, 2, 3, 4], interval: 0.1)

    assert_operator times.size, :>=, 4
    times.each_cons(2) { |a, b| assert_operator b - a, :>=, 0.5 - 1e-9 }
  end

  def test_wait_for_imports_times_out_naming_the_pending_ones
    stub_request(:get, %r{/projects/1/imports/\d}).to_return(json(200, import_body(status: 'queued')))

    error = assert_raises(SDK::WaitTimeoutError) { @client.wait_for_imports(1, [4, 5], timeout: 3, interval: 1) }

    assert_match(/4, 5/, error.message)
  end

  def test_wait_for_imports_with_no_imports_is_a_no_op
    assert_empty @client.wait_for_imports(1, [])
  end

  def test_push_without_wait_exposes_the_import_id_for_wait_for_imports
    stub_request(:put,
                 "#{BASE}/projects/1/files/2/locales/fr/content").to_return(json(202, import_body(id: 12, status: 'queued')))
    stub_request(:get, "#{BASE}/projects/1/imports/12").to_return(json(200, import_body(id: 12, status: 'succeeded')))

    result = @client.push(1, 2, 'fr', 'x', wait: false)

    assert_equal [12], @client.wait_for_imports(1, [result.import.id]).map(&:id)
  end
end
