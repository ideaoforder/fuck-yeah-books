module Shelf
  # Bulk edits from the library list. Each book is updated on its own, so a
  # book that can't take the change (e.g. a rated book set back to "want")
  # is skipped and reported instead of failing the batch.
  module Bulk
    ACTIONS = {
      "status" => "Set status", "owned" => "Mark owned", "unowned" => "Mark not owned",
      "add_tag" => "Add tag", "remove_tag" => "Remove tag",
      "read_on" => "Set date read", "clear_read_dates" => "Clear date read",
      "add_to_list" => "Add to list",
      "refresh" => "Refresh metadata",
      "delete" => "Delete"
    }.freeze

    Result = Struct.new(:changed, :skipped, :errors, :note) do
      def to_s
        return note if note
        msg = "#{changed} #{changed == 1 ? 'book' : 'books'} updated"
        msg += ". #{skipped} skipped: #{errors.uniq.first(2).join('; ')}" if skipped.positive?
        msg
      end
    end

    module_function

    def apply(ids, action, value = nil)
      raise ArgumentError, "Unknown action #{action.inspect}" unless ACTIONS.key?(action)
      value = value.to_s.strip
      raise ArgumentError, "#{ACTIONS[action]} needs a value" if %w[status add_tag remove_tag read_on add_to_list].include?(action) && value.empty?
      list = action == "add_to_list" ? (ReadingList[value.to_i] or raise ArgumentError, "No such reading list") : nil
      raise ArgumentError, "That list isn't yours" if list && !list.owned_by?(Current.user)
      date = action == "read_on" ? parse_date(value) : nil

      result = Result.new(0, 0, [])

      # Lookups are slow and rate-limited, so they run in the background. They
      # only fill blanks (genres, first-published year, cover…), never edits.
      if action == "refresh"
        n = Book.where(id: Array(ids).map(&:to_i)).count
        started = Enricher.enrich_all_in_background(Book.where(id: Array(ids).map(&:to_i)))
        result.changed = started ? n : 0
        result.note = started ? "Refreshing #{n} #{n == 1 ? 'book' : 'books'} in the background (about #{(n * 1.5).ceil} seconds). Reload to see results." : "A refresh is already running. Try again when it finishes."
        return result
      end
      DB.transaction do
        Book.where(id: Array(ids).map(&:to_i)).each do |book|
          case action
          when "delete" then book.destroy
          when "status" then book.status = value
          when "owned" then book.owned = true
          when "unowned" then book.owned = false
          when "add_tag" then book.tags = (book.tag_list | [value]).join(", ")
          when "remove_tag" then book.tags = (book.tag_list.reject { _1.casecmp?(value) }).join(", ").then { _1.empty? ? nil : _1 }
          end
          next result.changed += 1 if action == "delete"
          if action == "add_to_list"
            list.add!(book) ? result.changed += 1 : (result.skipped += 1; result.errors << "#{book.display_title} is already on #{list.name}")
            next
          end
          if %w[read_on clear_read_dates].include?(action)
            result.changed += 1 if action == "read_on" ? set_read_date(book, date) : clear_read_dates(book)
            next
          end

          if book.valid?
            result.changed += 1 if book.save_changes
          else
            result.skipped += 1
            result.errors << (book.errors[:rating].any? && action == "status" ?
                              "#{book.display_title} is rated (clear the rating first)" :
                              "#{book.display_title}: #{book.errors.full_messages.first}")
            book.refresh
          end
        end
      end
      result
    end

    # Sets the date on the book's most recent read (the one a stray ✓ Read
    # would have created), or logs one if there are none. Marks it read.
    def set_read_date(book, date)
      latest = book.reads.max_by { [_1.finished_on ? 1 : 0, _1.finished_on || Date.new(0), _1.id] }
      if latest
        started = latest.started_on && latest.started_on <= date ? latest.started_on : nil
        latest.update(finished_on: date, started_on: started)
      else
        book.add_read(finished_on: date)
      end
      book.update(status: "read") unless book.rateable?
      true
    end

    # "Read it, don't know when": keeps the reads (and the read count) but
    # drops their dates, so they stop counting as recent reading.
    def clear_read_dates(book)
      book.reads_dataset.exclude(started_on: nil, finished_on: nil).update(started_on: nil, finished_on: nil).positive?
    end

    def parse_date(value)
      Date.iso8601(value)
    rescue Date::Error
      raise ArgumentError, "#{value.inspect} isn't a date (use YYYY-MM-DD)"
    end
  end
end
