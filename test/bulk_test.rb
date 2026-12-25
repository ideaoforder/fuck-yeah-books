require_relative "test_helper"

class BulkTest < ShelfTest
  include Rack::Test::Methods
  include Shelf
  def app = Shelf::App

  def books
    @a = Book.create(title: "A", status: "want", tags: "family")
    @b = Book.create(title: "B", status: "read", rating: 4.0)
    @c = Book.create(title: "C", status: "reading", owned: true)
  end

  def test_set_status_skips_books_that_cant_take_it
    books
    r = Bulk.apply([@a.id, @b.id, @c.id], "status", "not_interested")
    assert_equal [2, 1], [r.changed, r.skipped]
    assert_match(/skipped: B is rated \(clear the rating first\)/, r.to_s)
    assert_equal %w[not_interested read not_interested], [@a, @b, @c].map { _1.refresh.status }
  end

  def test_owned_tags_delete
    books
    Bulk.apply([@a.id, @b.id], "owned")
    assert_equal [true, true, true], [@a, @b, @c].map { _1.refresh.owned }
    Bulk.apply([@c.id], "unowned")
    refute @c.refresh.owned

    Bulk.apply([@a.id, @b.id], "add_tag", "kids")
    assert_equal ["family, kids", "kids"], [@a.refresh.tags, @b.refresh.tags]
    Bulk.apply([@a.id, @b.id], "remove_tag", "KIDS")
    assert_equal ["family", nil], [@a.refresh.tags, @b.refresh.tags]

    @b.add_read(finished_on: Date.today)
    r = Bulk.apply([@b.id, @c.id], "delete")
    assert_equal 2, r.changed
    assert_equal [@a.id], Book.select_map(:id)
    assert_equal 0, Read.count
  end

  def test_rejects_unknown_action_and_missing_value
    assert_raises(ArgumentError) { Bulk.apply([1], "explode") }
    assert_raises(ArgumentError) { Bulk.apply([1], "add_tag", " ") }
  end

  def test_bulk_route
    books
    header "Referer", "/?status=owned"
    post "/books/bulk", ids: [@a.id, @c.id], bulk_action: "status", value: "not_interested"
    assert last_response.redirect?
    assert_equal "/?status=owned", URI(last_response.location).request_uri
    assert_equal %w[not_interested not_interested], [@a, @c].map { _1.refresh.status }
    follow_redirect!
    assert_includes last_response.body, "2 books updated"

    post "/books/bulk", bulk_action: "owned"
    follow_redirect!
    assert_includes last_response.body, "Select some books first."
  end

  def test_list_has_bulk_controls_and_not_interested_tab
    books
    Bulk.apply([@a.id], "status", "not_interested")
    get "/"
    assert_includes last_response.body, %(id="bulk")
    assert_includes last_response.body, %(name="ids[]" value="#{@a.id}" form="bulk")
    assert_includes last_response.body, %(<option value="family">)
    get "/?status=not_interested"
    assert_includes last_response.body, "Not interested <small>1"
    assert_includes last_response.body, %(>A</a>)
    refute_includes last_response.body, %(>C</a>)
  end

  def test_not_interested_roundtrips_and_survives_reimport
    Enricher.import(fixture("goodreads_library_export.csv"))
    cf = Book.first(title: "Catching Fire")
    cf.update(status: "not_interested")

    # Re-importing the old to-read shelf doesn't undo it…
    Enricher.import(fixture("goodreads_library_export.csv"))
    assert_equal "not_interested", cf.refresh.status

    # …and it survives a Goodreads-CSV and Booklog round trip.
    csv = Exporters::GoodreadsCsv.call(Book.order(:id).all)
    assert_match(/Catching Fire.*not-interested/, csv)
    json = JSON.generate(Booklog.export(Book.order(:id).all))
    setup
    Enricher.import(csv)
    assert_equal "not_interested", Book.first(title: "Catching Fire").status
    setup
    Enricher.import(json)
    assert_equal "not_interested", Book.first(title: "Catching Fire").status
  end

  def test_not_interested_cannot_be_rated
    b = Book.create(title: "X", status: "not_interested")
    refute b.rateable?
    patch "/books/#{b.id}/rating", rating: "3"
    assert_equal 422, last_response.status
  end

  def test_set_date_read_fixes_the_accidental_today_read
    old = Book.create(title: "Infinite Jest", status: "want")
    post "/books/#{old.id}/finish"                       # the ✓ Read after scanning
    never = Book.create(title: "Gravity's Rainbow", status: "want")
    reread = Book.create(title: "Dune", status: "read")
    reread.add_read(finished_on: Date.new(2006, 3, 1))
    reread.add_read(started_on: Date.today - 10, finished_on: Date.today)

    r = Bulk.apply([old.id, never.id, reread.id], "read_on", "2006-06-15")
    assert_equal 3, r.changed
    assert_equal [Date.new(2006, 6, 15)], old.refresh.reads.map(&:finished_on), "today's read re-dated, not duplicated"
    assert_equal ["read", [Date.new(2006, 6, 15)]], [never.refresh.status, never.reads.map(&:finished_on)]
    assert_equal [[nil, Date.new(2006, 3, 1)], [nil, Date.new(2006, 6, 15)]],
                 reread.refresh.reads.map { [_1.started_on, _1.finished_on] }.sort_by { _1[1] },
                 "only the latest read moves; a start date after the new finish is dropped"
  end

  def test_clear_read_dates_keeps_the_read_count
    b = Book.create(title: "Old Favorite", status: "read", rating: 4.0)
    b.add_read(finished_on: Date.new(2005, 1, 1))
    b.add_read(started_on: Date.today - 3, finished_on: Date.today)
    r = Bulk.apply([b.id], "clear_read_dates")
    assert_equal 1, r.changed
    assert_equal [[nil, nil], [nil, nil]], b.refresh.reads.map { [_1.started_on, _1.finished_on] }
    assert_equal ["read", 4.0], [b.status, b.rating]
    assert_equal 0, Bulk.apply([b.id], "clear_read_dates").changed, "nothing left to clear"
  end

  def test_bad_date
    b = Book.create(title: "X")
    assert_raises(ArgumentError) { Bulk.apply([b.id], "read_on", "sometime in 2006") }
    assert_raises(ArgumentError) { Bulk.apply([b.id], "read_on", "") }
  end

  def test_edit_single_read_dates
    b = Book.create(title: "X", status: "want")
    read = b.add_read(started_on: Date.new(2026, 11, 20))
    patch "/reads/#{read.id}", finished_on: "2026-11-25"
    assert_equal [Date.new(2026, 11, 20), Date.new(2026, 11, 25), "read"],
                 [read.refresh.started_on, read.finished_on, b.refresh.status]
    patch "/reads/#{read.id}", started_on: "", finished_on: ""
    assert_equal [nil, nil], [read.refresh.started_on, read.finished_on]
    patch "/reads/#{read.id}", finished_on: "nope"
    follow_redirect!
    assert_includes last_response.body, "not a valid date"
    get "/books/#{b.id}"
    assert_includes last_response.body, %(name="finished_on" value="")
  end

  def test_refresh_metadata_in_background
    Enricher.pause = 0
    Lookup.http = lambda do |url|
      { "works/OL1W.json" => { "subjects" => ["Science fiction", "Classic Literature"], "first_publish_date" => "1965" } }
        .find { |k, _| url.include?(k) }&.last
    end
    dune = Book.create(title: "Dune", authors: "Frank Herbert", openlibrary_work: "OL1W")
    mine = Book.create(title: "Mine", authors: "Me", openlibrary_work: "OL1W", genres: "Comfort reads")
    r = Bulk.apply([dune.id, mine.id], "refresh")
    assert_match(/Refreshing 2 books in the background/, r.to_s)
    sleep 0.02 while Enricher.status[:running]
    assert_equal ["Science Fiction, Classics", 1965], [dune.refresh.genres, dune.original_year]
    assert_equal "Comfort reads", mine.refresh.genres, "never overwrites what you set"
    get "/"
    assert_includes last_response.body, %(<option value="refresh">Refresh metadata</option>)
  ensure
    Enricher.pause = nil
    Lookup.http = ->(url) { FAKE_OL[url] }
  end
end
