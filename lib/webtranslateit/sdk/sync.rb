# frozen_string_literal: true

require 'digest'
require 'uri'
require 'fileutils'
require 'tempfile'

module WebTranslateIt
  module SDK
    # One file of a sync. `status` is :downloaded, :unchanged, :skipped or :failed; `reason`
    # says why for the last three; `error` holds the exception of a :failed one.
    SyncEntry = Struct.new(:file_id, :locale_code, :path, :status, :reason, :error, keyword_init: true)

    # What a sync did, file by file.
    SyncSummary = Struct.new(:entries) do # rubocop:disable Lint/StructNewOverride
      %i[downloaded unchanged skipped failed].each do |status|
        define_method(status) { entries.select { |e| e.status == status } }
      end
    end

    # Downloads the files of a project that changed. Built by Client#sync.
    class Syncer
      MAX_NOT_READY_RETRIES = 5

      def initialize(client, project_id, directory, locales:, concurrency:, &on_event)
        @client = client
        @project_id = project_id
        @directory = directory.to_s
        @locales = locales && Array(locales)
        raise ArgumentError, 'concurrency must be an integer >= 1' unless concurrency.is_a?(Integer) && concurrency >= 1

        @concurrency = concurrency
        @on_event = on_event
        @lock = Mutex.new
      end

      def run
        FileUtils.mkdir_p(@directory)
        @root = File.realpath(@directory)
        items = manifest
        results = Array.new(items.size)
        queue = enqueue(items, results)
        @errors = Queue.new
        workers = Array.new([@concurrency, queue.size].min) { Thread.new { work(queue, results) } }
        workers.each { |t| t.report_on_exception = false }.each(&:join) # every worker stops before we raise
        raise @errors.pop unless @errors.empty?

        SyncSummary.new(results)
      end

      private

      def manifest
        scopes = @locales ? @locales.map { |code| { locale: code } } : [{}]
        scopes.flat_map { |scope| @client.paginate(:files, :list_file_manifest, project_id: @project_id, **scope).to_a }
      end

      # Later entries for a path already in the manifest are skipped, not downloaded twice.
      def enqueue(items, results)
        queue = Queue.new
        seen = {}
        items.each_with_index do |item, index|
          key = item.path.to_s.gsub(%r{/+}, '/')
          if seen[key]
            record(results, index, entry(item, :skipped, 'duplicate path'))
          else
            seen[key] = true
            queue << [item, index]
          end
        end
        queue.close
        queue
      end

      def work(queue, results)
        while @errors.empty? && (job = queue.pop)
          item, index = job
          record(results, index, process(item))
        end
      rescue StandardError => e
        @errors << e # the other workers see it and stop taking files
      end

      def record(results, index, entry)
        @lock.synchronize do
          results[index] = entry
          @on_event&.call(entry)
        end
      end

      def process(item)
        path = safe_path(item.path)
        local_md5 = File.file?(path) ? Digest::MD5.file(path).hexdigest : nil
        return entry(item, :unchanged, 'local copy matches the checksum') if current?(item, local_md5)

        download(item, path, local_md5)
      rescue UnsafePathError => e
        entry(item, :skipped, e.message)
      rescue AuthenticationError
        raise
      rescue Error, SystemCallError => e
        entry(item, :failed, e.message, e)
      end

      # Only a known checksum can prove a local copy current (some files have none).
      def current?(item, local_md5)
        item.up_to_date && item.checksum && local_md5 && local_md5 == item.checksum.to_s.downcase
      end

      def download(item, path, local_md5)
        response = fetch(item, local_md5)
        return entry(item, :skipped, 'file_not_ready: the server is still importing it') unless response
        return entry(item, :unchanged, 'not modified (304)') if response.status == 304

        write_atomically(path, response.body)
        entry(item, :downloaded)
      end

      # Returns nil when the file is still not ready after the retries.
      def fetch(item, local_md5)
        headers = { 'Accept' => 'application/octet-stream' }
        headers['If-None-Match'] = %("#{local_md5}") if local_md5
        locale = URI.encode_www_form_component(item.locale_code)
        url = "/projects/#{@project_id}/files/#{item.file_id}/locales/#{locale}/content"
        tries = 0
        begin
          @client.transport.request(:get, url, headers: headers, accept: [304])
        rescue ConflictError => e
          raise unless e.code == 'file_not_ready'
          raise if (e.retry_after || 0) > @client.max_retry_wait
          return nil if (tries += 1) > MAX_NOT_READY_RETRIES

          @client.sleeper.call(e.retry_after || 1)
          retry
        end
      end

      def write_atomically(path, bytes)
        FileUtils.mkdir_p(File.dirname(path))
        mode = File.file?(path) ? File.stat(path).mode & 0o7777 : 0o666 & ~File.umask
        tmp = Tempfile.new(['.wti-', '.tmp'], File.dirname(path), binmode: true)
        begin
          tmp.write(bytes)
          tmp.close
          File.chmod(mode, tmp.path)
          File.rename(tmp.path, path)
        ensure
          tmp.close!
        end
      end

      # Resolves a server path under the target directory, or raises UnsafePathError: absolute
      # paths, "..", NUL bytes and symlinks that lead out are all refused.
      def safe_path(relative)
        parts = relative.to_s.split(%r{[/\\]}, -1)
        unsafe!(relative) if relative.to_s.empty? || relative.include?("\0") || relative.match?(%r{\A([/\\]|[A-Za-z]:)}) ||
                             parts.include?('..')

        target = File.expand_path(File.join(@root, relative)) # not expand_path(relative): it expands "~"
        unsafe!(relative) unless inside?(target)
        unsafe!(relative) unless inside?(resolve_existing(target), allow_root: true)
        target
      end

      # realpath of the target, or of its deepest existing ancestor (a dangling symlink is unsafe).
      def resolve_existing(path)
        probe = path
        probe = File.dirname(probe) until File.exist?(probe) || File.symlink?(probe)
        File.realpath(probe)
      rescue SystemCallError
        '/'
      end

      def inside?(path, allow_root: false)
        (allow_root && path == @root) || path.start_with?(@root + File::SEPARATOR)
      end

      def unsafe!(relative)
        raise UnsafePathError, "refusing path outside the target directory: #{relative.inspect}"
      end

      def entry(item, status, reason = nil, error = nil)
        SyncEntry.new(file_id: item.file_id, locale_code: item.locale_code, path: item.path, status: status,
                      reason: reason, error: error)
      end
    end
  end
end
