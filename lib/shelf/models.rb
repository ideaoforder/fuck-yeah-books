require "date"

module Shelf
  class Book < Sequel::Model(DB[:books])
    plugin :timestamps, update_on_create: true
    plugin :validation_helpers

    READS_ORDER = [Sequel.asc(:finished_on, nulls: :first), :id].freeze

    one_to_many :all_reads,  class: "Shelf::Read", order: READS_ORDER   # everyone's
    one_to_many :user_books, class: "Shelf::UserBook"
    one_to_many :borrows,    class: "Shelf::Borrow", order: Sequel.desc(:borrowed_on)

    # --- per-person reading data -------------------------------------------
    # status, rating, review, reviewed_on and notes live in user_books, one row
    # per reader. On a Book they read and write the *current user's* row
    # (Shelf::Current.user), so `book.rating = 4; book.save_changes` just works.
    PERSONAL = %i[status rating review reviewed_on notes].freeze

    PERSONAL.each do |attr|
      define_method(attr) { Current.user ? entry.public_send(attr) : nil }
      define_method(:"#{attr}=") { |v| entry.public_send(:"#{attr}=", v) }
    end

    # This book's UserBook for a reader (built, unsaved, if they have none).
    def entry(user = Current.user)
      raise ArgumentError, "no current user" unless user
      (@entries ||= {})[user.id] ||= (id && UserBook.first(user_id: user.id, book_id: id)) || UserBook.new(user_id: user.id)
    end

    # Someone else's entry, read-only; nil if they have none.
    def entry_for(user)
      return nil unless user && id
      @entries&.[](user.id) || UserBook.first(user_id: user.id, book_id: id)
    end

    # Load the current user's entries for many books in one query (list pages).
    def self.preload_entries(books, user = Current.user)
      return books unless user && books.any?
      found = UserBook.where(user_id: user.id, book_id: books.map(&:id)).to_hash(:book_id)
      books.each { |b| b.instance_variable_set(:@entries, { user.id => found[b.id] || UserBook.new(user_id: user.id) }) }
    end

    # Books left-joined to a reader's user_books row as `ub`, for filtering and
    # sorting on personal fields in SQL.
    def self.with_entries(user = Current.user)
      dataset.left_join(Sequel[:user_books].as(:ub), { Sequel[:ub][:book_id] => Sequel[:books][:id], Sequel[:ub][:user_id] => user.id })
             .select_all(:books)
    end

    # The current reader's reads of this book.
    def reads
      return [] unless id && Current.user
      @reads ||= reads_dataset.order(*READS_ORDER).all
    end

    def reads_dataset = Read.where(book_id: id, user_id: Current.user&.id)

    def add_read(attrs)
      @reads = nil
      Read.create(attrs.merge(book_id: id, user_id: Current.user.id))
    end

    def refresh
      @entries = nil
      @reads = nil
      super
    end

    def entries_dirty? = @entries&.values&.any? { |e| e.new? ? !e.blank? : e.modified? }

    # Book-column changes go through Sequel as usual; personal changes ride
    # along. save_changes on a book whose only change is personal still
    # validates (rating vs status) and saves the entry.
    def save_changes(opts = OPTS)
      result = super
      return result if result
      return nil unless entries_dirty?
      raise Sequel::ValidationFailed, self unless valid?
      save_entries
      self
    end

    def after_save
      super
      save_entries
    end

    def save_entries
      @entries&.each_value do |e|
        next if e.new? && e.blank?
        e.book_id ||= id
        e.new? ? e.save : e.save_changes
      end
    end

    FORMATS  = %w[hardcover paperback ebook audiobook other].freeze
    STATUSES = { "want" => "Want to read", "reading" => "Reading", "read" => "Read", "dnf" => "Did not finish",
                 "not_interested" => "Not interested" }.freeze
    EDITABLE = %i[isbn13 title subtitle authors publisher published_year original_year pages format cover_url
                  status owned rating review reviewed_on tags genres notes].freeze

    # Used when merging/importing: higher wins. "Not interested" ties with "want",
    # so re-importing an old to-read shelf never overrides your choice.
    STATUS_RANK = { "not_interested" => 0, "want" => 0, "reading" => 1, "dnf" => 2, "read" => 3 }.freeze

    # "The Hobbit: or There and Back Again" + "J. R. R. Tolkien" → "hobbit|tolkien"
    def self.match_key(title, authors)
      fold = ->(s) { s.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, "").downcase.gsub("&", " and ") }
      t = fold.(title).sub(/\s*[:(\[].*/, "").sub(/\A\s*(the|a|an)\s+/, "").gsub(/[^a-z0-9]/, "")
      a = fold.(authors.to_s.split(/[;,]/).first).split.last.to_s.gsub(/[^a-z0-9]/, "")
      "#{t}|#{a}"
    end

    def match_key = self.class.match_key(title, authors)

    def before_validation
      self.isbn13 = ISBN.normalize(isbn13) if isbn13
      self.isbn10 ||= ISBN.to10(isbn13)
      self.format = nil if format.to_s.empty?
      if Current.user
        self.status = nil if status == ""
        self.status = "want" if new? && status.nil? # whoever adds a book starts as "want"
      end
      self.tags = Genres.normalize_list(tags) if tags
      self.genres = Genres.normalize_list(genres) if genres
      super
    end

    def before_save
      self.added_on ||= Date.today
      super
    end

    def validate
      super
      errors.add(:title, "or a valid ISBN is required") if title.to_s.strip.empty? && isbn13.nil?
      errors.add(:status, "is not valid") unless status.nil? || STATUSES.key?(status)
      validates_includes FORMATS, :format, allow_nil: true
      if rating && !(rating > 0 && rating <= 5 && (rating * 4 % 1).zero?)
        errors.add(:rating, "must be between 0.25 and 5, in quarter steps")
      end
      if rating && !rateable?
        errors.add(:rating, "can only be set on books you've read (or DNF'd)")
      end
    end

    def display_title = title.to_s.strip.empty? ? "ISBN #{isbn13}" : title
    def author_list   = authors.to_s.split(";").map(&:strip).reject(&:empty?)
    def tag_list      = tags.to_s.split(",").map(&:strip).reject(&:empty?)
    def genre_list    = genres.to_s.split(",").map(&:strip).reject(&:empty?)
    # Year for display and sorting: when the work first came out, else this edition's.
    def year          = original_year || published_year
    def last_read_on  = reads.map(&:finished_on).compact.max
    def current_borrow = borrows.find { _1.returned_on.nil? }
    def community_rating = gr_avg_rating || ol_avg_rating

    # size: "M" (~180px wide) or "L" (~500px). Open Library covers are stored
    # at M and resized on request; other sources are used as stored.
    def cover_src(size = "M")
      if cover_url.to_s.match?(%r{covers\.openlibrary\.org/.*-[SML]\.jpg})
        cover_url.sub(/-[SML]\.jpg/, "-#{size}.jpg")
      else
        cover_url || (isbn13 && "https://covers.openlibrary.org/b/isbn/#{isbn13}-#{size}.jpg?default=false")
      end
    end

    # Fill in blanks from Open Library / Google Books, and refresh community
    # ratings. Never overwrites something you've already set.
    def enrich!
      meta = (isbn13 && Lookup.by_isbn(isbn13)) || {}
      if meta.empty? && !title.to_s.empty?
        meta = Lookup.search(title, author_list.first) || {}
      end
      subjects = Array(meta.delete(:subjects)) # raw subjects/categories, not a column
      meta.each { |k, v| self[k] = v if self[k].nil? || self[k] == "" }
      self.cover_url = meta[:cover_url] if meta[:cover_url] && Lookup.low_res_cover?(cover_url)

      # One fetch of the work gives its first publication year, its subjects
      # (for genres) and a fallback cover when this edition has none.
      work_id = openlibrary_work || meta[:openlibrary_work]
      w = Lookup.work(work_id) || {}
      self.original_year ||= w[:original_year]
      if genres.to_s.empty?
        found = Genres.from(subjects + Array(w[:subjects]))
        self.genres = found.join(", ") if found.any?
      end
      if cover_url.to_s.empty?
        self.cover_url = w[:cover_url] || (isbn13 && Lookup.google_books(isbn13)&.dig(:cover_url))
      end

      if work_id && (r = Lookup.ratings(work_id))
        set(r)
      elsif meta[:ol_avg_rating]
        set(meta.slice(:ol_avg_rating, :ol_rating_count))
      end

      self.looked_up_at = Time.now
      save_changes(validate: false)
      !meta.empty?
    end

    RATEABLE = %w[read dnf].freeze

    def rateable? = RATEABLE.include?(status)

    # Inline rating. nil clears it.
    def rate!(value)
      self.rating = value
      save_changes
    end

    # Undo "read": back to want (or reading), drop the rating (ratings are for
    # read books), and remove a read finished today (an accidental ✓ Read).
    # Older reads and the review text are kept.
    def unread!(new_status = "want")
      raise ArgumentError, "#{new_status} isn't an unread status" if RATEABLE.include?(new_status)
      DB.transaction do
        reads_dataset.where(finished_on: Date.today).delete
        self.rating = nil
        self.status = new_status
        save_changes
      end
      refresh
    end

    # Record a finished read (or start one) and bump status accordingly.
    def log_read!(started_on: nil, finished_on: nil)
      add_read(started_on: started_on, finished_on: finished_on)
      update(status: finished_on ? "read" : "reading")
    end
  end

  # One reader's status/rating/review/notes for one book.
  class UserBook < Sequel::Model(DB[:user_books])
    plugin :timestamps, update_on_create: true
    many_to_one :user, class: "Shelf::User"
    many_to_one :book, class: "Shelf::Book"

    def blank? = Book::PERSONAL.all? { self[_1].nil? || self[_1] == "" }

    def before_save
      changed = changed_columns
      if (changed.include?(:review) || changed.include?(:rating)) && !changed.include?(:reviewed_on) &&
         (review.to_s.strip != "" || rating)
        self.reviewed_on = Date.today
      end
      super
    end
  end

  class Read < Sequel::Model(DB[:reads])
    many_to_one :book, class: "Shelf::Book"
    many_to_one :user, class: "Shelf::User"
  end

  class Borrow < Sequel::Model(DB[:borrows])
    plugin :validation_helpers
    many_to_one :book, class: "Shelf::Book"

    def validate
      super
      validates_presence %i[borrowed_by borrowed_on]
    end

    def days_out = ((returned_on || Date.today) - borrowed_on).to_i
  end
end
