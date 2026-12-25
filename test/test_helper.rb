ENV["SHELF_DB"] = ":memory:"
ENV["APP_ENV"] = "test"
ENV["SHELF_SCRYPT_LOG_N"] = "10" # fast hashing in tests only
require "minitest/autorun"
require "rack/test"
require_relative "../app"

FIXTURES = File.join(__dir__, "fixtures")

# Canned Open Library responses so tests never touch the network.
FAKE_OL = {
  "https://openlibrary.org/api/books?bibkeys=ISBN:9780547928227&format=json&jscmd=data" => {
    "ISBN:9780547928227" => {
      "key" => "/books/OL25426716M", "title" => "The Hobbit",
      "authors" => [{ "name" => "J.R.R. Tolkien" }], "publishers" => [{ "name" => "Mariner" }],
      "publish_date" => "2012", "number_of_pages" => 300,
      "cover" => { "medium" => "https://covers.openlibrary.org/b/id/1-M.jpg" },
      "identifiers" => { "goodreads" => ["5907"] }
    }
  },
  "https://openlibrary.org/isbn/9780547928227.json" => { "physical_format" => "Paperback", "works" => [{ "key" => "/works/OL262758W" }] },
  "https://openlibrary.org/works/OL262758W/ratings.json" => { "summary" => { "average" => 4.256, "count" => 812 } }
}.freeze

Shelf::Lookup.http = ->(url) { FAKE_OL[url] }

class ShelfTest < Minitest::Test
  PASSWORD = "correct horse battery"

  def setup
    %i[reading_list_items reading_lists borrows reads user_books books users].each { Shelf::DB[_1].delete }
    Shelf::LoginThrottle.reset!
    @me = make_user("Mark", "mark@example.com")
    Shelf::Current.user = @me
    log_in(@me) if respond_to?(:post) # Rack::Test classes
  end

  def teardown
    Shelf::Current.user = nil
  end

  def make_user(name, email)
    u = Shelf::User.new(name: name, email: email)
    u.password = PASSWORD
    u.save
  end

  # Read attributes through the model (personal ones live in user_books).
  def attrs(book, *keys) = keys.map { book.public_send(_1) }

  def log_in(user)
    post "/login", email: user.email, password: PASSWORD
    raise "login failed: #{last_response.status}" unless last_response.redirect?
  end

  def fixture(name) = File.read(File.join(FIXTURES, name))
end
