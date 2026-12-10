# frozen_string_literal: true

require 'test_helper'
require 'digest'

class SyncTest < Minitest::Test
  include TestHelper

  SDK = WebTranslateIt::SDK

  def md5(text) = Digest::MD5.hexdigest(text)

  def content_url(file_id = 1, locale = 'fr') = "#{BASE}/projects/1/files/#{file_id}/locales/#{locale}/content"

  def in_tmp(&)
    Dir.mktmpdir('wti-sync', &)
  end

  def test_skips_an_identical_up_to_date_file_without_downloading
    in_tmp do |dir|
      File.write(File.join(dir, 'fr.yml'), 'fr: same')
      stub_manifest(manifest_item('fr.yml', md5('fr: same')))

      summary = @client.sync(1, dir)

      assert_equal %i[unchanged], summary.entries.map(&:status)
      assert_not_requested :get, content_url
    end
  end

  def test_downloads_a_changed_file_with_if_none_match_and_writes_atomically
    in_tmp do |dir|
      File.write(File.join(dir, 'fr.yml'), 'old')
      stub_manifest(manifest_item('fr.yml', md5('new')))
      stub = stub_request(:get, content_url).with(headers: { 'If-None-Match' => %("#{md5('old')}") })
                                            .to_return(status: 200, body: 'new')

      summary = @client.sync(1, dir)

      assert_requested stub
      assert_equal 1, summary.downloaded.size
      assert_equal 'new', File.read(File.join(dir, 'fr.yml'))
      assert_empty Dir.glob(File.join(dir, '.wti-*')), 'no temp file left behind'
    end
  end

  def test_a_failed_download_leaves_the_old_file_intact
    in_tmp do |dir|
      File.write(File.join(dir, 'fr.yml'), 'old')
      stub_manifest(manifest_item('fr.yml', md5('new')))
      stub_request(:get, content_url).to_return(json(404, error_body('not_found')))

      summary = @client.sync(1, dir)

      assert_equal %i[failed], summary.entries.map(&:status)
      assert_instance_of SDK::NotFoundError, summary.failed.first.error
      assert_equal 'old', File.read(File.join(dir, 'fr.yml'))
    end
  end

  def test_creates_directories_and_sends_no_if_none_match_for_a_new_file
    in_tmp do |dir|
      stub_manifest(manifest_item('config/locales/fr.yml', md5('x')))
      stub_request(:get, content_url).with { |req| !req.headers.key?('If-None-Match') }.to_return(status: 200, body: 'x')

      @client.sync(1, dir)

      assert_equal 'x', File.read(File.join(dir, 'config/locales/fr.yml'))
    end
  end

  def test_304_counts_as_unchanged
    in_tmp do |dir|
      File.write(File.join(dir, 'fr.yml'), 'same')
      stub_manifest(manifest_item('fr.yml', md5('same'), up_to_date: false))
      stub_request(:get, content_url).to_return(status: 304)

      summary = @client.sync(1, dir)

      assert_equal %i[unchanged], summary.entries.map(&:status)
      assert_equal 'same', File.read(File.join(dir, 'fr.yml'))
    end
  end

  def test_refuses_paths_that_escape_the_directory
    in_tmp do |dir|
      evil = ['../evil', '/etc/evil', 'a/../../evil', 'a/..', '', "nul\0.yml", 'C:\\evil', '..\\evil']
      stub_manifest(*evil.each_with_index.map { |path, i| manifest_item(path, 'x', file_id: i + 1) })

      summary = @client.sync(1, File.join(dir, 'out'))

      assert_equal Array.new(evil.size, :skipped), summary.entries.map(&:status)
      assert_match(/outside the target directory/, summary.skipped.first.reason)
      assert_not_requested :get, %r{/content}
      refute_path_exists File.join(dir, 'evil')
    end
  end

  def test_refuses_a_symlink_that_leaves_the_directory
    in_tmp do |dir|
      outside = Dir.mktmpdir('wti-outside')
      out = File.join(dir, 'out')
      FileUtils.mkdir_p(out)
      File.symlink(outside, File.join(out, 'link'))
      File.symlink(File.join(outside, 'missing'), File.join(out, 'dangling'))
      stub_manifest(manifest_item('link/fr.yml', 'x'), manifest_item('dangling', 'x', file_id: 2))

      summary = @client.sync(1, out)

      assert_equal %i[skipped skipped], summary.entries.map(&:status)
      assert_empty Dir.children(outside)
    ensure
      FileUtils.remove_entry(outside) if outside
    end
  end

  def test_file_not_ready_is_retried_after_retry_after
    in_tmp do |dir|
      stub_manifest(manifest_item('fr.yml', md5('x')))
      stub_request(:get, content_url).to_return(
        json(409, error_body('file_not_ready'), 'Retry-After' => '2'), status: 200, body: 'x'
      )

      summary = @client.sync(1, dir)

      assert_equal %i[downloaded], summary.entries.map(&:status)
      assert_equal [2.0], @sleeps
    end
  end

  def test_file_not_ready_forever_is_skipped_with_a_reason
    in_tmp do |dir|
      stub_manifest(manifest_item('fr.yml', md5('x')))
      stub_request(:get, content_url).to_return(json(409, error_body('file_not_ready'), 'Retry-After' => '1'))

      summary = @client.sync(1, dir)

      assert_equal %i[skipped], summary.entries.map(&:status)
      assert_match(/file_not_ready/, summary.skipped.first.reason)
    end
  end

  def test_yields_an_event_per_file_and_lists_every_manifest_page
    in_tmp do |dir|
      stub_request(:get, "#{BASE}/projects/1/file_manifest").with { |req| !req.uri.query.to_s.include?('cursor') }.to_return(
        json(200, manifest_page([manifest_item('a.yml', md5('a'), file_id: 1)], has_more: true, next_cursor: 'p2'))
      )
      stub_request(:get, "#{BASE}/projects/1/file_manifest").with(query: hash_including('cursor' => 'p2')).to_return(
        json(200, manifest_page([manifest_item('b.yml', md5('b'), file_id: 2)]))
      )
      stub_request(:get, content_url(1)).to_return(status: 200, body: 'a')
      stub_request(:get, content_url(2)).to_return(status: 200, body: 'b')
      events = []

      summary = @client.sync(1, dir) { |entry| events << entry.path }

      assert_equal %w[a.yml b.yml], events.sort
      assert_equal 2, summary.downloaded.size
    end
  end

  def test_locales_filter_is_sent_to_the_manifest
    in_tmp do |dir|
      stub = stub_request(:get, "#{BASE}/projects/1/file_manifest").with(query: hash_including('locale' => 'de'))
                                                                   .to_return(json(200, manifest_page([])))

      @client.sync(1, dir, locales: ['de'])

      assert_requested stub
    end
  end

  def test_runs_downloads_four_at_a_time
    in_tmp do |dir|
      stub_manifest(*(1..8).map { |i| manifest_item("f#{i}.yml", md5('x'), file_id: i) })
      current = 0
      peak = 0
      lock = Mutex.new
      stub_request(:get, %r{/content\z}).to_return do
        lock.synchronize { peak = [peak, current += 1].max }
        sleep 0.05
        lock.synchronize { current -= 1 }
        { status: 200, body: 'x' }
      end

      summary = @client.sync(1, dir)

      assert_equal 8, summary.downloaded.size
      assert_operator peak, :<=, 4
      assert_operator peak, :>, 1
    end
  end
end
