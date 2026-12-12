# frozen_string_literal: true

require 'digest'
require 'uri'

module WebTranslateIt
  module SDK
    # Result of Client#download. `status` is :downloaded or :not_modified (then `body` is nil);
    # `etag` is the quoted ETag as the server sent it and `checksum` the same without quotes.
    DownloadResult = Struct.new(:status, :body, :etag, :checksum, keyword_init: true) do
      def not_modified? = status == :not_modified
    end

    # Result of Client#create_file: the generated SourceFile and its FileImport.
    CreateFileResult = Struct.new(:file, :import, keyword_init: true)

    # Result of Client#archive: the generated FileArchive (with `skipped_files`) and the zip's bytes.
    ArchiveResult = Struct.new(:archive, :body, keyword_init: true)

    # Client operations that wrap several requests: single-file download, create-and-wait, and
    # building an archive. Included by Client.
    module Operations
      MAX_NOT_READY_RETRIES = 5
      MIN_ARCHIVE_GAP = 1.0 # seconds between two polls of an archive

      # Downloads one file in one language. With `etag:` (as the API returned it, or a bare MD5)
      # the server answers 304 when nothing changed. A 409 file_not_ready is retried after its
      # Retry-After (at most 5 times, never above max_retry_wait); after that the ConflictError
      # is raised. Other errors are the typed ones.
      def download(project_id, file_id, locale_code, etag: nil)
        headers = { 'Accept' => 'application/octet-stream' }
        headers['If-None-Match'] = quote_etag(etag) if etag
        locale = URI.encode_www_form_component(locale_code)
        response = fetch_content("/projects/#{project_id}/files/#{file_id}/locales/#{locale}/content", headers)
        not_modified = response.status == 304
        new_etag = response.headers['ETag'] || headers['If-None-Match']
        DownloadResult.new(status: not_modified ? :not_modified : :downloaded, body: (response.body unless not_modified),
                           etag: new_etag, checksum: new_etag&.delete_prefix('W/')&.delete('"'))
      end

      # Creates a source file from raw bytes (`body`: Pathname, IO or String of bytes, as in #push)
      # at `path`, then, with wait: true (default), waits for its import and raises
      # ImportFailedError if it fails. Returns a CreateFileResult.
      def create_file(project_id, path, body, wait: true, timeout: 300, interval: 1.0, &progress)
        created = files.create_file(path, project_id, read_source(body))
        import = created.file_import
        import = wait_for_import(project_id, import.id, timeout: timeout, interval: interval, &progress) if wait && import
        CreateFileResult.new(file: created.file, import: import)
      end

      # One import, as getImport answers it.
      def import_status(project_id, import_id) = imports.get_import(project_id, import_id)

      # One zip with every file of some languages (`locales`, all of them by default), built by the
      # server in the background: asks for it, polls every `interval` seconds (1 at least) and downloads it. The
      # entries are named after the `path` of the manifest. Files left out are in
      # `result.archive.skipped_files`: get those with #download. A block receives the archive after
      # each poll (`files_done` of `files_total`). Raises ArchiveFailedError when the server could
      # not build it and WaitTimeoutError after `timeout` seconds.
      def archive(project_id, locales: nil, timeout: 1800, interval: 1.0, &progress)
        request = locales ? { file_archive_create: Generated::FileArchiveCreate.new(locales: locales) } : {}
        archive = wait_for_archive(project_id, archives.create_archive(project_id, request), timeout, interval, &progress)
        body = @transport.request(:get, "/projects/#{project_id}/archives/#{archive.id}/content",
                                  headers: { 'Accept' => 'application/octet-stream' }).body
        unless Digest::MD5.hexdigest(body) == archive.checksum
          raise ResponseParseError.new("archive #{archive.id} does not match its checksum", status: 200)
        end

        ArchiveResult.new(archive: archive, body: body)
      end

      private

      def wait_for_archive(project_id, archive, timeout, interval)
        deadline = @clock.call + timeout
        interval = [interval.to_f, MIN_ARCHIVE_GAP].max
        loop do
          yield archive if block_given?
          return archive if archive.status == Generated::FileArchiveStatus::SUCCEEDED
          raise ArchiveFailedError, archive if archive.status == Generated::FileArchiveStatus::FAILED
          if @clock.call + interval > deadline
            raise WaitTimeoutError.new("archive #{archive.id} not finished after #{timeout}s",
                                       archive: archive)
          end

          @sleeper.call(interval)
          archive = archives.get_archive(project_id, archive.id)
        end
      end

      def fetch_content(url, headers)
        tries = 0
        begin
          @transport.request(:get, url, headers: headers, accept: [304])
        rescue ConflictError => e
          raise unless e.code == 'file_not_ready' && (e.retry_after || 0) <= @max_retry_wait
          raise if (tries += 1) > MAX_NOT_READY_RETRIES

          wait = e.retry_after || 1
          @on_retry&.call(attempt: tries, wait: wait, error: e)
          @sleeper.call(wait)
          retry
        end
      end
    end
  end
end
