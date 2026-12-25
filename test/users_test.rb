require_relative "test_helper"

class UsersTest < ShelfTest
  include Rack::Test::Methods
  include Shelf
  def app = Shelf::App

  def as(user, &) = Current.as(user, &)

  def test_password_hashing
    d = Password.create("hunter2hunter2")
    assert_match(/\Ascrypt\$10\$8\$1\$/, d)
    assert Password.verify("hunter2hunter2", d)
    refute Password.verify("hunter2hunter3", d)
    refute Password.verify("x", "garbage")
    u = User.new(name: "X", email: "x@example.com")
    u.password = "short"
    refute u.valid?
    assert_includes u.errors[:password].first, "at least 8"
  end

  def test_login_wall
    post "/logout"
    get "/"
    assert_equal "/login", URI(last_response.location).path
    get "/books/new"
    assert_includes last_response.location, "next=%2Fbooks%2Fnew"
    get "/api/library", q: "x"
    assert_equal 401, last_response.status
    get "/export.json"
    assert_equal 302, last_response.status

    # public: login page, shared lists, static files
    get "/login"
    assert last_response.ok?
    get "/style.css"
    assert last_response.ok?
    get "/l/nope"
    assert_equal 404, last_response.status, "public path reaches the route (404 = not shared), no redirect"

    post "/login", email: "MARK@example.com ", password: "wrong"
    assert_equal 401, last_response.status
    assert_includes last_response.body, "don&#39;t match"
    post "/login", email: "mark@example.com", password: PASSWORD, next: "//evil.example/x"
    assert_equal "/", URI(last_response.location).path, "no open redirect"
    post "/logout"
    post "/login", email: "mark@example.com", password: PASSWORD, next: "/books/new"
    assert_equal "/books/new", URI(last_response.location).path
    get "/"
    assert_includes last_response.body, "Log out"
  end

  def test_throttle
    post "/logout"
    LoginThrottle::MAX.times { post "/login", email: "mark@example.com", password: "nope" }
    post "/login", email: "mark@example.com", password: PASSWORD
    assert_equal 429, last_response.status, "even the right password is refused while throttled"
  end

  def test_two_readers_one_library
    kate = make_user("Kate", "kate@example.com")
    dune = Book.create(title: "Dune", authors: "Frank Herbert", status: "read", rating: 5.0, review: "Mark's take")
    dune.add_read(finished_on: Date.new(2006, 1, 1))

    as(kate) do
      b = Book[dune.id]
      assert_nil b.status, "Kate hasn't shelved it"
      assert_empty b.reads
      b.status = "read"
      b.rating = 3.0
      b.save_changes
      b.log_read!(finished_on: Date.new(2024, 2, 2))
    end

    dune.refresh
    assert_equal ["read", 5.0, "Mark's take", [Date.new(2006, 1, 1)]], [*attrs(dune, :status, :rating, :review), dune.reads.map(&:finished_on)]
    as(kate) { assert_equal [3.0, nil, [Date.new(2024, 2, 2)]], [Book[dune.id].rating, Book[dune.id].review, Book[dune.id].reads.map(&:finished_on)] }

    # shared fields are shared
    as(kate) { Book[dune.id].update(tags: "sci-fi", owned: true) }
    assert_equal ["sci-fi", true], [dune.refresh.tags, dune.owned]

    # library tabs and sorting are per reader
    neuro = Book.create(title: "Neuromancer", status: "want")
    get "/?status=read"
    assert_includes last_response.body, ">Dune<"
    get "/?status=none"
    refute_includes last_response.body, ">Neuromancer<"
    post "/logout"
    log_in(kate)
    get "/?status=none"
    assert_includes last_response.body, ">Neuromancer<", "Kate never shelved it"
    assert_includes last_response.body, "No status <small>1"
    get "/books/#{dune.id}"
    assert_includes last_response.body, "Mark · Read", "household line shows the other reader"
    get "/compare"
    assert_includes last_response.body, "Dune" if dune.gr_avg_rating
    get "/export.json"
    d = JSON.parse(last_response.body)["itemListElement"].find { _1["name"] == "Dune" }
    assert_equal 3.0, d.dig("review", "reviewRating", "ratingValue"), "exports are the logged-in reader's"
    refute_includes last_response.body, "Mark's take"
    _ = neuro
  end

  def test_import_goes_to_the_importing_reader
    kate = make_user("Kate", "kate@example.com")
    Enricher.import(fixture("goodreads_library_export.csv"))
    as(kate) do
      Enricher.import(fixture("goodreads_library_export.csv"))
      dune = Book.first(title: "Dune")
      assert_equal ["read", 5.0], attrs(dune, :status, :rating)
      assert_equal 3, Book.count, "same books, not duplicates"
    end
    assert_equal 2, UserBook.where(book_id: Book.first(title: "Dune").id).count
  end

  def test_merge_keeps_both_readers
    kate = make_user("Kate", "kate@example.com")
    a = Book.create(title: "Dune", authors: "Frank Herbert", status: "read", rating: 4.0)
    b = Book.create(title: "Dune", authors: "Frank Herbert", isbn13: "9780441013593")
    as(kate) do
      bk = Book[b.id]
      bk.update(status: "read", rating: 2.5)
      bk.add_read(finished_on: Date.new(2020, 1, 1))
    end
    l = ReadingList.create(name: "L", user_id: @me.id)
    l.add!(b)
    Duplicates.merge!(a, [b])
    a.refresh
    assert_equal [4.0, "9780441013593"], [a.rating, a.isbn13]
    as(kate) { assert_equal [2.5, [Date.new(2020, 1, 1)]], [Book[a.id].rating, Book[a.id].reads.map(&:finished_on)] }
    assert_equal [a.id], l.refresh.items.map(&:book_id), "list membership follows the merge"
  end

  def test_lists_are_owned
    kate = make_user("Kate", "kate@example.com")
    dune = Book.create(title: "Dune", status: "read", rating: 4.5)
    mine = ReadingList.create(name: "Mark's picks", user_id: @me.id, show_ratings: true)
    mine.add!(dune, note: "yes")
    mine.share!

    post "/logout"
    log_in(kate)
    get "/lists"
    assert_includes last_response.body, "Mark&#39;s picks"
    assert_includes last_response.body, "· Mark's"
    get "/lists/#{mine.id}"
    assert last_response.ok?
    refute_includes last_response.body, "Share this list"
    refute_includes last_response.body, "Delete list"
    patch "/lists/#{mine.id}", name: "hijacked"
    assert_equal 403, last_response.status
    post "/lists/#{mine.id}/items", book_ids: [dune.id]
    assert_equal 403, last_response.status
    assert_raises(ArgumentError) { Current.as(kate) { Bulk.apply([dune.id], "add_to_list", mine.id.to_s) } }

    # Kate rates it 2; the shared page still shows the owner's rating
    Current.as(kate) { Book[dune.id].tap { _1.status = "read"; _1.rating = 2.0; _1.save_changes } }
    post "/logout"
    get "/l/#{mine.share_token}"
    assert_includes last_response.body, "4.5 ★"
    refute_includes last_response.body, "2 ★"
    assert_includes last_response.body, "from Mark"
  end

  # Runs bin/user against a throwaway file database.
  def test_placeholder_is_claimed_by_first_account
    db_path = "/tmp/shelf-claim-#{$$}.sqlite3"
    File.delete(db_path) if File.exist?(db_path)
    env = { "SHELF_DB" => db_path, "APP_ENV" => "test", "SHELF_PASSWORD" => "longenoughpw", "SHELF_SCRYPT_LOG_N" => "10" }
    seed = %(require "./app"; Shelf::DB[:users].insert(name: "Owner"); Shelf::DB[:books].insert(title: "Old"); ) +
           %(Shelf::DB[:user_books].insert(user_id: 1, book_id: 1, status: "read", rating: 4.0))
    assert system(env, "ruby", "-e", seed, chdir: ROOT)

    out = IO.popen(env, ["ruby", "bin/user", "add", "Mark Smith", "Mark@Example.com"], chdir: ROOT, &:read)
    assert_includes out, "takes over the existing library"
    out = IO.popen(env, ["ruby", "bin/user", "add", "Kate", "kate@example.com"], chdir: ROOT, &:read)
    assert_includes out, "Created Kate"
    list = IO.popen(env, ["ruby", "bin/user", "list"], chdir: ROOT, &:read)
    assert_match(/1\s+Mark Smith\s+mark@example.com\s+1 books/, list)
    assert_match(/2\s+Kate\s+kate@example.com\s+0 books/, list)
  ensure
    File.delete(db_path) if db_path && File.exist?(db_path)
  end

  def test_migration_007_moves_personal_data
    db = Sequel.sqlite
    dir = File.join(ROOT, "db/migrations")
    Sequel::Migrator.run(db, dir, target: 6)
    b = db[:books].insert(title: "Dune", status: "read", rating: 4.5, review: "Spice", notes: "n")
    db[:reads].insert(book_id: b, finished_on: Date.new(2006, 1, 1))
    db[:borrows].insert(book_id: b, borrowed_by: "Sam", borrowed_on: Date.today)
    Sequel::Migrator.run(db, dir, target: 7)
    uid = db[:users].get(:id)
    assert_equal [["Owner", nil]], db[:users].select_map(%i[name email])
    assert_equal [[uid, "read", 4.5, "Spice", "n"]], db[:user_books].select_map(%i[user_id status rating review notes])
    assert_equal [uid], db[:reads].select_map(:user_id)
    assert_equal 1, db[:borrows].count
    refute db[:books].columns.include?(:rating)
  end
end
