# frozen_string_literal: true

module WebTranslateIt
  module SDK
    # Waiting for many imports at once. Included by Client.
    module ImportWaits
      MIN_POLL_GAP = 0.5 # seconds between two import polls: 2 requests per second at most
      IMPORTS_PER_PAGE = 500 # the most the API lists at once
      FINAL_IMPORT_STATUSES = [Generated::ImportStatus::SUCCEEDED, Generated::ImportStatus::FAILED].freeze

      # Waits for several imports with few requests: it reads the list of the project's imports,
      # newest first and 500 at a time, every `interval` seconds (2 requests per second at most).
      # Yields each import as soon as it is final (succeeded or failed; a failure is not raised)
      # and returns them in the order they finished. Raises WaitTimeoutError after `timeout`
      # seconds. An import that is gone does not stop the wait for the others: its NotFoundError is
      # raised at the end.
      def wait_for_imports(project_id, import_ids, interval: 1.0, timeout: 300, &block)
        pending = import_ids.map { |id| Integer(id) }.uniq
        gone = {}
        deadline = @clock.call + timeout
        finished = []
        gap = 0
        until pending.empty?
          poll_imports(project_id, pending, gap, deadline, gone) do |import|
            pending.delete(import.id)
            finished << import
            block&.call(import)
          end
          pending -= gone.keys
          gap = [MIN_POLL_GAP, interval.to_f].max
        end
        raise gone.values.first if gone.any?

        finished
      end

      private

      # Looks once at every pending import, after `gap` seconds, and yields the final ones page by
      # page, so that a timeout loses none. An import the list does not show is asked for by its id;
      # if it is gone, its NotFoundError goes in `gone`.
      def poll_imports(project_id, pending, gap, deadline, gone, &block)
        pause(gap, deadline, pending)
        unseen = pending.one? ? pending.dup : list_pending(project_id, pending.dup, deadline, &block)
        unseen.each_with_index do |id, index|
          pause(MIN_POLL_GAP, deadline, pending) unless pending.one? && index.zero?
          yield_final([import_status(project_id, id)], &block)
        rescue NotFoundError => e
          gone[id] = e
        end
      end

      # Reads the list of imports, the newest first, and yields the final ones among `unseen`.
      # Returns the ids it did not see. Ids only grow: past the smallest one there is nothing to find.
      def list_pending(project_id, unseen, deadline, &)
        oldest = unseen.min
        cursor = nil
        loop do
          page = imports.list_imports(project_id, { limit: IMPORTS_PER_PAGE, cursor: cursor }.compact)
          seen = page.data.select { |import| unseen.delete(import.id) }
          yield_final(seen.reverse, &)
          return unseen if unseen.empty? || !page.has_more || page.data.empty? || page.data.last.id <= oldest

          cursor = next_cursor(page, Set[cursor])
          pause(MIN_POLL_GAP, deadline, unseen)
        end
      end

      def yield_final(imports, &)
        imports.select { |import| FINAL_IMPORT_STATUSES.include?(import.status) }.each(&)
      end

      def pause(seconds, deadline, pending)
        raise WaitTimeoutError, "#{name_ids(pending)} not finished in time" if @clock.call + seconds > deadline

        @sleeper.call(seconds) if seconds.positive?
      end

      def name_ids(ids)
        more = " and #{ids.size - 10} more" if ids.size > 10
        "imports #{ids.first(10).join(', ')}#{more}"
      end
    end
  end
end
