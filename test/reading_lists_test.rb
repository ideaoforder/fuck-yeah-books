require_relative "test_helper"

class ReadingListsTest < ShelfTest
  include Rack::Test::Methods
  include Shelf
  def app = Shelf::App

  def setup
    super
    %i[reading_list_items reading_lists].each { DB[_1].delete }
    @dune = Book.create(title: "Dune", authors: "Frank Herbert", status: "read", rating: 4.5, original_year: 1965,
                        genres: "Science Fiction", review: "PRIVATE REVIEW", notes: "PRIVATE NOTES",
                        openlibrary_work: "OL893415W", isbn13: "9780441013593")
    @dune.add_read(finished_on: Date.new(2006, 1, 1))
    @dune.add_borrow(borrowed_by: "Sam", borrowed_on: Date.new(2025, 1, 1))
    @neuro = Book.create(title: "Neuromancer", authors: "William Gibson", status: "want")
    @mm = Book.create(title: "Middlemarch", authors: "George Eliot")
  end

  def make_list
    post "/lists", name: "Start here", description: "Sci-fi for Sam"
    ReadingList.first
  end

  def test_create_add_reorder_note_remove
    l = make_list
    assert_equal "/lists/#{l.id}", URI(last_response.location).path

    post "/lists/#{l.id}/items", book_ids: [@dune.id, @neuro.id, @mm.id]
    post "/lists/#{l.id}/items", book_ids: [@dune.id] # duplicate is ignored
    assert_equal %w[Dune Neuromancer Middlemarch], l.refresh.books.map(&:title)

    mm_item = l.items.last
    patch "/lists/#{l.id}/items/#{mm_item.id}", move: "top"
    assert_equal %w[Middlemarch Dune Neuromancer], l.refresh.books.map(&:title)
    patch "/lists/#{l.id}/items/#{mm_item.id}", move: "down"
    assert_equal %w[Dune Middlemarch Neuromancer], l.refresh.books.map(&:title)
    assert_equal [1, 2, 3], l.items.map(&:position)

    patch "/lists/#{l.id}/items/#{mm_item.id}", note: "  Long, worth it.  "
    assert_equal "Long, worth it.", mm_item.refresh.note
    delete "/lists/#{l.id}/items/#{mm_item.id}"
    assert_equal %w[Dune Neuromancer], l.refresh.books.map(&:title)

    get "/lists/#{l.id}"
    assert last_response.ok?
    assert_includes last_response.body, "Share this list"
    get "/lists"
    assert_includes last_response.body, "2 books"
  end

  def test_sharing_lifecycle_and_privacy
    l = make_list
    l.add!(@dune, note: "Start with this one")
    l.add!(@neuro)

    get "/l/whatever"
    assert_equal 404, last_response.status

    post "/lists/#{l.id}/share"
    token = l.refresh.share_token
    assert_equal 16, token.size

    get "/l/#{token}"
    body = last_response.body
    assert last_response.ok?
    assert_includes body, "Start here"
    assert_includes body, "Sci-fi for Sam"
    assert_includes body, "Start with this one"
    assert_includes body, "Frank Herbert · 1965"
    assert_includes body, %(<meta property="og:title" content="Start here">)
    %w[PRIVATE\ REVIEW PRIVATE\ NOTES Sam\ · 4.5 /books/ href="/lists Want\ to\ read].each do |secret|
      refute_includes body.sub("Sci-fi for Sam", ""), secret, "public page leaks #{secret.inspect}"
    end

    # ratings only when the list says so
    patch "/lists/#{l.id}", name: "Start here", description: "Sci-fi for Sam", show_ratings: "1"
    get "/l/#{token}"
    assert_includes last_response.body, "4.5 ★"

    get "/l/#{token}.json"
    json = JSON.parse(last_response.body)
    assert_equal ["ItemList", "Start here", 2], json.values_at("@type", "name", "numberOfItems")
    first = json["itemListElement"].first
    assert_equal ["ListItem", 1, "Start with this one", "Dune", 4.5],
                 [first["@type"], first["position"], first["description"], first.dig("item", "name"),
                  first.dig("item", "review", "reviewRating", "ratingValue")]
    raw = last_response.body
    %w[PRIVATE readingStatus reads borrows privateNotes owned].each { refute_includes raw, _1 }

    # regenerate kills the old link; stop sharing kills all
    post "/lists/#{l.id}/share", regenerate: "1"
    get "/l/#{token}"
    assert_equal 404, last_response.status
    new_token = l.refresh.share_token
    refute_equal token, new_token
    delete "/lists/#{l.id}/share"
    get "/l/#{new_token}"
    assert_equal 404, last_response.status
  end

  def test_shared_json_imports_into_another_library
    l = make_list
    l.add!(@dune)
    l.share!
    get "/l/#{l.share_token}.json"
    json = last_response.body
    %i[borrows reads reading_list_items reading_lists books].each { DB[_1].delete }
    r = Enricher.import(json)
    assert_equal 1, r.created
    b = Book.first
    assert_equal ["Dune", "9780441013593", 1965, "Science Fiction", "want", nil],
                 b.values.values_at(:title, :isbn13, :original_year, :genres, :status, :rating)
  end

  def test_book_page_and_bulk_add
    l = make_list
    get "/books/#{@dune.id}"
    assert_includes last_response.body, "Add to list"
    post "/lists/#{l.id}/items", book_ids: [@dune.id], return_to: "/books/#{@dune.id}"
    assert_equal "/books/#{@dune.id}", URI(last_response.location).path
    get "/books/#{@dune.id}"
    assert_includes last_response.body, %(On <a href="/lists/#{l.id}">Start here</a>)

    post "/lists", name: "From a book", book_ids: [@neuro.id], return_to: "/books/#{@neuro.id}"
    assert_equal ["Neuromancer"], ReadingList.first(name: "From a book").books.map(&:title)

    r = Bulk.apply([@dune.id, @neuro.id, @mm.id], "add_to_list", l.id.to_s)
    assert_equal [2, 1], [r.changed, r.skipped]
    assert_equal %w[Dune Neuromancer Middlemarch], l.refresh.books.map(&:title)
    get "/"
    assert_includes last_response.body, %(<option value="#{l.id}">Start here</option>)
  end

  def test_library_search_api_and_delete
    l = make_list
    l.add!(@dune)
    get "/api/library", q: "un", list: l.id
    res = JSON.parse(last_response.body)
    assert_equal [["Dune", true]], res.map { [_1["title"], _1["on_list"]] }

    delete "/lists/#{l.id}"
    assert_nil ReadingList[l.id]
    assert Book[@dune.id], "deleting a list keeps the books"
    @dune.destroy
    assert_equal 0, DB[:reading_list_items].count, "deleting a book removes it from lists"
  end
end
