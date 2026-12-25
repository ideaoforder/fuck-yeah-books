require_relative "test_helper"

class GenresTest < ShelfTest
  include Rack::Test::Methods
  include Shelf
  def app = Shelf::App

  def teardown = Lookup.http = ->(url) { FAKE_OL[url] }

  def test_mapping
    g = ->(*s) { Genres.from(s) }
    assert_equal ["Science Fiction"], g.("Science fiction", "Hugo Award winner", "nyt:hardcover-fiction=2020-01-01")
    assert_equal ["Fiction"], g.("Fiction", "New York (N.Y.) -- History -- Fiction", "American literature -- History and criticism")
    assert_equal ["History", "Science"], g.("History", "Civilization -- History", "Human evolution")
    assert_equal ["Literary Fiction"], g.("Fiction / Literary")
    assert_equal ["Historical Fiction"], g.("Historical fiction", "Great Britain -- History -- Fiction")
    assert_equal ["True Crime"], g.("True crime", "Nonfiction")
    assert_equal [], g.("Accessible book", "Protected DAISY")
    assert_equal 4, g.("Fantasy", "Horror", "Mystery", "Romance", "Poetry").size
  end

  def test_normalize_list
    assert_equal "sci-fi, Mystery", Genres.normalize_list(" sci-fi,Mystery , mystery,, Sci-Fi ")
    assert_nil Genres.normalize_list(" , ")
  end

  def test_enrich_fills_original_year_and_genres_from_the_work
    Lookup.http = lambda do |url|
      FAKE_OL[url] || (url.end_with?("works/OL262758W.json") &&
        { "subjects" => ["Fantasy fiction", "Juvenile fiction", "Dragons"], "first_publish_date" => "September 21, 1937" }) || nil
    end
    b = Book.create(isbn13: "9780547928227")
    b.enrich!
    assert_equal [1937, 2012, "Fantasy, Children's"], b.refresh.values.values_at(:original_year, :published_year, :genres)

    mine = Book.create(title: "The Hobbit", authors: "Tolkien", openlibrary_work: "OL262758W", genres: "comfort reads")
    mine.enrich!
    assert_equal "comfort reads", mine.refresh.genres, "your own genres are never overwritten"
  end

  def test_goodreads_import_reads_original_year_and_exports_roundtrip
    Enricher.import(fixture("goodreads_library_export.csv"))
    dune = Book.first(title: "Dune")
    assert_equal [1965, 2005], [dune.original_year, dune.published_year]
    dune.update(genres: "Science Fiction, Classics")

    json = Booklog.export(Book.order(:id).all)
    d = json["itemListElement"].find { _1["name"] == "Dune" }
    assert_equal [{ "@type" => "Book", "datePublished" => "1965" }, ["Science Fiction", "Classics"]], d.values_at("exampleOfWork", "genre")
    csv = Exporters::GoodreadsCsv.call(Book.order(:id).all)
    assert_equal "1965", CSV.parse(csv, headers: true).find { _1["Title"] == "Dune" }["Original Publication Year"]

    setup
    Enricher.import(JSON.generate(json))
    assert_equal [1965, "Science Fiction, Classics"], Book.first(title: "Dune").values.values_at(:original_year, :genres)
  end

  def library
    @dune = Book.create(title: "Dune", authors: "Frank Herbert", status: "read", original_year: 1965, published_year: 2005,
                        genres: "Science Fiction, Classics", tags: "favorites, 100%_done", owned: true)
    @neuro = Book.create(title: "Neuromancer", authors: "William Gibson", status: "want", original_year: 1984,
                         genres: "Science Fiction", tags: "cyberpunk")
    @mm = Book.create(title: "Middlemarch", authors: "George Eliot", status: "read", published_year: 1871, genres: "Classics",
                      tags: "100xxdone")
    @none = Book.create(title: "Mystery Book", authors: "Anon")
  end

  def titles = last_response.body.scan(%r{class="title" href="/books/\d+">([^<]+)</a>}).flatten

  def test_filter_by_genre_and_tag
    library
    get "/?genre=science%20fiction"
    assert_equal %w[Neuromancer Dune], titles
    get "/?genre=Science+Fiction&status=read"
    assert_equal %w[Dune], titles
    assert_match(/Want to read <small>1</, last_response.body, "tab counts follow the genre filter")
    get "/?tag=favorites&owned=1"
    assert_equal %w[Dune], titles
    get "/?tag=100%25_done"
    assert_equal %w[Dune], titles, "% and _ are literal, not wildcards"
    get "/?tag=fav"
    assert_includes last_response.body, "Nothing matches", "tags match whole values only"
    get "/?q=classics"
    assert_equal %w[Middlemarch Dune], titles, "search covers genres"
    get "/?genre=Classics"
    assert_includes last_response.body, %(<option selected>Classics</option>)
    assert_includes last_response.body, %(href="/?genre=Classics&amp;status=read")
  end

  def test_sort_by_publication
    library
    get "/?sort=published"
    assert_equal ["Middlemarch", "Dune", "Neuromancer", "Mystery Book"], titles, "first-published year, else edition year; unknown last"
    get "/?sort=published_desc"
    assert_equal ["Neuromancer", "Dune", "Middlemarch", "Mystery Book"], titles
    assert_includes last_response.body, "Frank Herbert · 1965 · Science Fiction, Classics"
  end

  def test_book_page_and_edit
    library
    get "/books/#{@dune.id}"
    assert_includes last_response.body, %(href="/?genre=Science+Fiction")
    assert_includes last_response.body, %(href="/?tag=favorites")
    assert_includes last_response.body, "First published"
    patch "/books/#{@none.id}", book: { title: "Mystery Book", genres: "Mystery,  mystery , Noir", original_year: "1950" }
    assert_equal ["Mystery, Noir", 1950], @none.refresh.values.values_at(:genres, :original_year)
  end
end
