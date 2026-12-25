require "sinatra/base"
require "json"
require "date"

require_relative "lib/shelf/env"
require_relative "lib/shelf/db"
require_relative "lib/shelf/isbn"
require_relative "lib/shelf/lookup"
require_relative "lib/shelf/genres"
require_relative "lib/shelf/models"
require_relative "lib/shelf/users"
require_relative "lib/shelf/duplicates"
require_relative "lib/shelf/reading_lists"
require_relative "lib/shelf/bulk"
require_relative "lib/shelf/importers/base"
require_relative "lib/shelf/importers/goodreads"
require_relative "lib/shelf/importers/storygraph"
require_relative "lib/shelf/booklog"
require_relative "lib/shelf/exporters/goodreads_csv"
require_relative "lib/shelf/enricher"
require_relative "lib/shelf/backup"

module Shelf
  # Signs session cookies. Set SESSION_SECRET in production; in development
  # one is generated and saved to .env so logins survive restarts.
  SESSION_SECRET = ENV["SESSION_SECRET"].to_s.then do |secret|
    next secret if secret.bytesize >= 64
    abort "SESSION_SECRET (64+ chars) is required in production: openssl rand -hex 64" if ENV["APP_ENV"] == "production"
    SecureRandom.hex(64).tap do |fresh|
      unless ENV["APP_ENV"] == "test"
        File.open(File.join(ROOT, ".env"), "a") { _1.puts "SESSION_SECRET=#{fresh}" }
        warn "[shelf] generated SESSION_SECRET and saved it to .env"
      end
    end
  end

  # Slows password guessing: after MAX failures for an email or IP within
  # WINDOW, further attempts are refused until the window passes. In-memory,
  # which is fine for a single-process app.
  module LoginThrottle
    MAX = 8
    WINDOW = 15 * 60
    @fails = Hash.new { |h, k| h[k] = [] }
    @lock = Mutex.new

    def self.blocked?(*keys) = @lock.synchronize { keys.any? { recent(_1).size >= MAX } }
    def self.fail!(*keys) = @lock.synchronize { keys.each { @fails[_1] << Time.now } }
    def self.clear!(*keys) = @lock.synchronize { keys.each { @fails.delete(_1) } }
    def self.reset! = @lock.synchronize { @fails.clear }

    def self.recent(key)
      @fails[key].reject! { _1 < Time.now - WINDOW }
      @fails[key]
    end
  end

  class App < Sinatra::Base
    set :root, ROOT
    set :method_override, true
    mime_type :webmanifest, "application/manifest+json"
    # Any Host header: works on the LAN (iPad) and behind a reverse proxy.
    set :host_authorization, { permitted_hosts: [] }

    set :sessions, key: "shelf.session", same_site: :lax, httponly: true,
                   expire_after: 60 * 60 * 24 * 365, secure: ENV["APP_ENV"] == "production"
    set :session_secret, SESSION_SECRET
    set :logging, true # request log to stderr (kamal app logs)

    # What a stranger may see. Static files (CSS, icons) are served before
    # filters run, so they're public too. Everything else needs a login.
    PUBLIC_PATHS = %r{\A/(up|login|l/[A-Za-z0-9_-]+(\.json)?)\z}

    before do
      @_prev_user = Current.user
      Current.user = (uid = session[:uid]) && User[uid]
      next if Current.user || request.path_info.match?(PUBLIC_PATHS)
      if request.path_info.start_with?("/api/") || (request.accept?("application/json") && !request.accept?("text/html"))
        halt 401, { "Content-Type" => "application/json" }, { error: "Log in first" }.to_json
      end
      redirect "/login?next=#{Rack::Utils.escape(request.fullpath)}"
    end

    after { Current.user = @_prev_user }

    helpers do
      def h(s) = Rack::Utils.escape_html(s.to_s)
      def simple_format(s) = h(s).gsub(/\r?\n/, "<br>")
      def stars(r) = r ? format("%g ★", r) : "—"
      def fmt_date(d) = d ? d.strftime("%b %-d, %Y") : "—"
      def today = Date.today.iso8601

      def cover(book, size = "M", klass = "cover")
        src = book.cover_src(size) or return %(<span class="#{klass} blank"></span>)
        %(<img class="#{klass}" src="#{h src}" loading="lazy" alt="" onerror="this.outerHTML='<span class=&quot;#{klass} blank&quot;></span>'">)
      end

      def delta(mine, theirs)
        return "" unless mine && theirs
        d = (mine - theirs).round(2)
        %(<span class="delta #{d.positive? ? 'up' : d.negative? ? 'down' : ''}">#{d.positive? ? '+' : ''}#{format('%.2f', d)}</span>)
      end

      def flash_msg = (m = session_flash) && %(<p class="flash">#{h m}</p>)
      def session_flash = request.cookies["flash"].tap { response.delete_cookie("flash") if _1 }
      def flash!(msg) = response.set_cookie("flash", value: msg, path: "/", httponly: true)

      # SQL: does the comma-separated column contain this exact value (any case)?
      def list_contains(col, value)
        esc = value.downcase.gsub(/[\\%_]/) { "\\#{_1}" }
        Sequel.lit("(',' || lower(replace(coalesce(#{col}, ''), ', ', ',')) || ',') LIKE ? ESCAPE '\\'", "%,#{esc},%")
      end

      def list_values(col)
        Book.exclude(col => nil).select_map(col).flat_map { _1.split(",").map(&:strip) }.reject(&:empty?)
            .uniq(&:downcase).sort_by(&:downcase)
      end

      def year_expr = Sequel.function(:coalesce, :original_year, :published_year)

      # A list the current user may change (only its owner).
      def own_list!(id = params["id"])
        list = ReadingList[id.to_i] or halt 404
        halt 403, "Only #{list.user&.first_name || 'its owner'} can change this list." unless list.owned_by?(Current.user)
        list
      end

      def book_status_json(book)
        { id: book.id, rating: book.rating, status: book.status, status_label: Book::STATUSES[book.status] }.to_json
      end

      # Clickable quarter-star rating widget (public/app.js). Hidden until the
      # book is read/DNF; app.js reveals it when "✓ Read" is clicked.
      def star_input(book)
        r = book.rating
        %(<span class="rate-slot" data-rate-for="#{book.id}"#{' hidden' unless book.rateable?}>) +
          %(<span class="stars" role="slider" tabindex="0" aria-label="Your rating" aria-valuemin="0" aria-valuemax="5" ) +
          %(aria-valuenow="#{r || 0}" data-id="#{book.id}" data-rating="#{r}" title="Click to rate (click again to clear)">) +
          %(<span class="fill" style="width:#{(r || 0) * 20}%"></span></span>) +
          %(<span class="stars-val">#{r ? format('%g', r) : ''}</span></span>)
      end

      def status_pill(book)
        %(<span class="pill #{book.status || 'none'}" data-status-for="#{book.id}">#{Book::STATUSES.fetch(book.status, 'No status')}</span>)
      end

      def unread_button(book)
        return "" unless book.rateable?
        today = book.reads.any? { _1.finished_on == Date.today }
        warn = [("your #{format('%g', book.rating)}★ rating" if book.rating), ("the read logged today" if today)].compact
        confirm = warn.empty? ? "" : %( onsubmit="return confirm('Mark unread? This removes #{warn.join(' and ')}.')")
        %(<form method="post" action="/books/#{book.id}/unread" class="inline"#{confirm}>) +
          %(<button class="small ghost" title="Back to Want to read">↺ Unread</button></form>)
      end

      def finish_button(book)
        return "" if %w[read not_interested].include?(book.status)
        %(<form method="post" action="/books/#{book.id}/finish" class="inline finish" data-id="#{book.id}">) +
          %(<button class="small ghost" title="Mark read, finished today">✓ Read</button></form>)
      end

      # Index URL keeping the current filters, with some overridden.
      def index_url(**changes)
        q = params.slice("q", "sort", "status", "owned", "genre", "tag").merge(changes.transform_keys(&:to_s)).reject { |_, v| v.nil? || v == "" }
        q.delete("status") if q["status"] == "owned"
        q.empty? ? "/" : "/?#{Rack::Utils.build_query(q)}"
      end

      def book_params
        attrs = params.fetch("book", {}).slice(*Book::EDITABLE.map(&:to_s))
        attrs["owned"] = attrs.key?("owned") if params["book"]
        attrs
      end
    end

    # Health check for Kamal's proxy: app booted and the database answers.
    get "/up" do
      DB.fetch("SELECT 1").single_value
      "ok"
    end

    # --- login ---------------------------------------------------------

    get "/login" do
      redirect "/" if Current.user
      @no_accounts = User.exclude(password_digest: nil).empty?
      erb :login
    end

    post "/login" do
      email = params["email"].to_s.strip.downcase
      keys = ["ip:#{request.ip}", "email:#{email}"]
      if LoginThrottle.blocked?(*keys)
        @error = "Too many attempts. Try again in a few minutes."
        halt 429, erb(:login)
      end
      user = User.authenticate(email, params["password"])
      unless user
        LoginThrottle.fail!(*keys)
        @error = "That email and password don't match."
        @email = email
        halt 401, erb(:login)
      end
      LoginThrottle.clear!(*keys)
      session.clear # new session id on login
      session[:uid] = user.id
      nxt = params["next"].to_s
      redirect nxt.start_with?("/") && !nxt.start_with?("//") ? nxt : "/"
    end

    post "/logout" do
      session.clear
      redirect "/login"
    end

    # --- library -------------------------------------------------------

    get "/" do
      # Filters compose: search + owned narrow the set the tab counts are
      # computed over; the status tab then picks within it.
      me = Current.user
      base = Book.with_entries(me)
      if (q = params["q"].to_s.strip) != ""
        like = "%#{q}%"
        base = base.where(Sequel.ilike(:title, like) | Sequel.ilike(:authors, like) | Sequel.ilike(:tags, like) |
                          Sequel.ilike(:genres, like) | { isbn13: ISBN.normalize(q) || q })
      end
      @owned = params["owned"]
      @owned = "1" if params["status"] == "owned" # old links
      @owned = nil unless %w[1 0].include?(@owned)
      base = base.where(owned: @owned == "1") if @owned
      @genre = params["genre"].to_s.strip.then { _1.empty? ? nil : _1 }
      @tag = params["tag"].to_s.strip.then { _1.empty? ? nil : _1 }
      base = base.where(list_contains(:genres, @genre)) if @genre
      base = base.where(list_contains(:tags, @tag)) if @tag

      @status = params["status"]
      @status = nil unless Book::STATUSES.key?(@status) || @status == "none"
      ds = case @status
           when nil then base
           when "none" then base.where(Sequel[:ub][:status] => nil)
           else base.where(Sequel[:ub][:status] => @status)
           end

      last_read = DB[:reads].where(book_id: Sequel[:books][:id], user_id: me.id).select { max(finished_on) }
      ds = ds.select_append(last_read.as(:last_read))
      @sort = params["sort"] || "added"
      ds = case @sort
           when "title"  then ds.order(Sequel.function(:lower, :title))
           when "author" then ds.order(Sequel.function(:lower, :authors), :title)
           when "rating" then ds.order(Sequel.desc(Sequel[:ub][:rating], nulls: :last), :title)
           when "read"   then ds.order(Sequel.desc(:last_read, nulls: :last))
           when "published" then ds.order(Sequel.asc(year_expr, nulls: :last), :title)
           when "published_desc" then ds.order(Sequel.desc(year_expr, nulls: :last), :title)
           else ds.order(Sequel.desc(Sequel[:books][:created_at]), Sequel.desc(Sequel[:books][:id]))
           end
      @books = Book.preload_entries(ds.eager(:borrows).all, me)
      @counts = base.unordered.group_and_count(Sequel[:ub][:status].as(:status)).to_h { [_1[:status] || "none", _1[:count]] }
      @counts["all"] = @counts.values.sum
      @all_tags = list_values(:tags)
      @all_genres = list_values(:genres)
      @enrich = Enricher.status
      @lists = ReadingList.where(user_id: Current.user.id).order(:name).all
      erb :index
    end

    get "/books/new" do
      @book = Book.new
      erb :new
    end

    post "/books" do
      @book = Book.new(book_params)
      if @book.valid?
        @book.save
        @book.enrich! if params["lookup"] && @book.isbn13
        redirect "/books/#{@book.id}"
      else
        erb :new
      end
    end

    # Add by ISBN (typed or scanned) from the regular form.
    post "/books/isbn" do
      res = Enricher.add_by_isbn(params["isbn"], status: params["status"], format: params["format"])
      flash!(res[:message])
      redirect res[:book] ? "/books/#{res[:book].id}" : "/books/new"
    end

    get "/books/:id" do
      @book = Book[params["id"]] or halt 404
      @lists = ReadingList.where(user_id: Current.user.id).order(:name).all
      @household = UserBook.where(book_id: @book.id).exclude(user_id: Current.user.id).exclude(status: nil).eager(:user).all
      @duplicate = Duplicates.match_for(@book)
      erb :show
    end

    get "/books/:id/edit" do
      @book = Book[params["id"]] or halt 404
      erb :edit
    end

    patch "/books/:id" do
      @book = Book[params["id"]] or halt 404
      old_rating = @book.rating
      @book.set_fields(book_params, Book::EDITABLE.map(&:to_s), missing: :skip)
      # Moving a rated book off read/DNF clears the rating, unless you also
      # typed a new rating (then the validation error explains the conflict).
      cleared = false
      if !@book.rateable? && @book.rating && @book.rating == old_rating
        @book.rating = nil
        cleared = true
      end
      if @book.valid?
        @book.save_changes
        flash!("Cleared your rating, since it's no longer marked read.") if cleared
        redirect "/books/#{@book.id}"
      else
        erb :edit
      end
    end

    post "/books/:id/unread" do
      book = Book[params["id"]] or halt 404
      book.unread!(params["status"] == "reading" ? "reading" : "want")
      flash!("Marked unread.")
      redirect "/books/#{book.id}"
    end

    delete "/books/:id" do
      Book[params["id"]]&.destroy
      flash!("Deleted.")
      redirect "/"
    end

    post "/books/:id/enrich" do
      book = Book[params["id"]] or halt 404
      flash!(book.enrich! ? "Metadata refreshed." : "Nothing found for this book.")
      redirect "/books/#{book.id}"
    end

    # Inline rating from the star widget. Empty rating clears it.
    patch "/books/:id/rating" do
      book = Book[params["id"]] or halt 404
      content_type :json
      value = params["rating"].to_s.strip
      book.rate!(value.empty? ? nil : Float(value))
      book_status_json(book)
    rescue ArgumentError, Sequel::ValidationFailed => e
      halt 422, { error: e.message }.to_json
    end

    # One-click "finished it today".
    post "/books/:id/finish" do
      book = Book[params["id"]] or halt 404
      book.log_read!(finished_on: Date.today)
      if request.accept?("application/json") && !request.accept?("text/html")
        content_type :json
        book_status_json(book)
      else
        redirect back
      end
    end

    get "/books/:id/review.json" do
      book = Book[params["id"]] or halt 404
      content_type :json
      JSON.pretty_generate(Booklog.review(book))
    end

    post "/books/bulk" do
      ids = Array(params["ids"])
      if ids.empty?
        flash!("Select some books first.")
      else
        flash!(Bulk.apply(ids, params["bulk_action"], params["value"]).to_s)
      end
      redirect back
    rescue ArgumentError => e
      flash!(e.message)
      redirect back
    end

    # --- reads -----------------------------------------------------------

    post "/books/:id/reads" do
      book = Book[params["id"]] or halt 404
      started = params["started_on"].to_s.empty? ? nil : Date.parse(params["started_on"])
      finished = params["finished_on"].to_s.empty? ? nil : Date.parse(params["finished_on"])
      book.log_read!(started_on: started, finished_on: finished)
      redirect "/books/#{book.id}"
    end

    # Edit a read's dates. Only fields present are changed; a blank value
    # clears that date ("read it, don't remember when").
    patch "/reads/:id" do
      read = Read[params["id"]] or halt 404
      %w[started_on finished_on].each do |f|
        next unless params.key?(f)
        read[f.to_sym] = params[f].to_s.strip.empty? ? nil : Date.iso8601(params[f])
      end
      read.save_changes
      read.book.update(status: "read") if read.finished_on && !read.book.rateable?
      redirect "/books/#{read.book_id}"
    rescue Date::Error
      flash!("That's not a valid date.")
      redirect "/books/#{read.book_id}"
    end

    delete "/reads/:id" do
      read = Read[params["id"]] or halt 404
      read.destroy
      redirect "/books/#{read.book_id}"
    end

    # --- borrows ---------------------------------------------------------

    get "/borrows" do
      @out = Borrow.where(returned_on: nil).order(:borrowed_on).eager(:book).all
      @history = Borrow.exclude(returned_on: nil).order(Sequel.desc(:returned_on)).limit(50).eager(:book).all
      erb :borrows
    end

    post "/books/:id/borrows" do
      book = Book[params["id"]] or halt 404
      b = Borrow.new(book_id: book.id, borrowed_by: params["borrowed_by"].to_s.strip,
                     borrowed_on: params["borrowed_on"].to_s.empty? ? Date.today : Date.parse(params["borrowed_on"]),
                     notes: params["notes"])
      b.valid? ? b.save : flash!(b.errors.full_messages.join(", "))
      redirect "/books/#{book.id}"
    end

    post "/borrows/:id/return" do
      b = Borrow[params["id"]] or halt 404
      b.update(returned_on: params["returned_on"].to_s.empty? ? Date.today : Date.parse(params["returned_on"]))
      redirect back
    end

    delete "/borrows/:id" do
      b = Borrow[params["id"]] or halt 404
      b.destroy
      redirect "/books/#{b.book_id}"
    end

    # --- scanning --------------------------------------------------------

    get "/scan" do
      erb :scan
    end

    post "/api/scan" do
      content_type :json
      body = JSON.parse(request.body.read) rescue params
      res = Enricher.add_by_isbn(body["code"], status: body["status"], format: body["format"])
      book = res.delete(:book)
      res[:book] = book && { id: book.id, title: book.display_title, authors: book.authors,
                             cover: book.cover_src("M"), url: "/books/#{book.id}" }
      status(res[:status] == "invalid" ? 422 : 200)
      res.to_json
    end

    # --- reading lists ---------------------------------------------------

    get "/lists" do
      @lists = ReadingList.order(Sequel.desc(:updated_at)).eager(:items, :user).all
      erb :lists
    end

    post "/lists" do
      list = ReadingList.new(name: params["name"].to_s.strip, description: params["description"], user_id: Current.user.id)
      halt 422, "A list needs a name" unless list.valid?
      list.save
      # Created from a book page or the bulk bar: add the book(s) straight away.
      Array(params["book_ids"]).each { (b = Book[_1.to_i]) && list.add!(b) }
      redirect params["return_to"].to_s.start_with?("/books/") ? params["return_to"] : "/lists/#{list.id}"
    end

    get "/lists/:id" do
      @list = ReadingList[params["id"]] or halt 404
      erb :list
    end

    patch "/lists/:id" do
      list = own_list!
      list.set(name: params["name"].to_s.strip, description: params["description"], show_ratings: params.key?("show_ratings"))
      list.valid? ? list.save_changes : flash!("A list needs a name.")
      redirect "/lists/#{list.id}"
    end

    delete "/lists/:id" do
      own_list!.destroy
      flash!("List deleted. The books are still in your library.")
      redirect "/lists"
    end

    post "/lists/:id/share" do
      list = own_list!
      list.share!
      flash!(params["regenerate"] ? "New link made. The old one no longer works." : "Sharing on.")
      redirect "/lists/#{list.id}"
    end

    delete "/lists/:id/share" do
      list = own_list!
      list.unshare!
      flash!("Sharing off. The link no longer works.")
      redirect "/lists/#{list.id}"
    end

    post "/lists/:id/items" do
      list = own_list!
      books = Book.where(id: Array(params["book_ids"]).map(&:to_i)).all
      added = books.count { list.add!(_1, note: params["note"]) }
      list.this.update(updated_at: Time.now)
      if request.accept?("application/json") && !request.accept?("text/html")
        content_type :json
        { added: added }.to_json
      else
        flash!(added.zero? ? "Already on #{list.name}." : "Added to #{list.name}.")
        redirect params["return_to"].to_s.start_with?("/") ? params["return_to"] : "/lists/#{list.id}"
      end
    end

    patch "/lists/:id/items/:item_id" do
      item = ReadingListItem.first(id: params["item_id"].to_i, reading_list_id: own_list!.id) or halt 404
      if params["move"]
        item.list.move!(item, params["move"])
      else
        item.update(note: params["note"].to_s.strip.then { _1.empty? ? nil : _1 })
      end
      redirect "/lists/#{item.reading_list_id}#item-#{item.id}"
    end

    delete "/lists/:id/items/:item_id" do
      item = ReadingListItem.first(id: params["item_id"].to_i, reading_list_id: own_list!.id) or halt 404
      item.destroy
      redirect "/lists/#{item.reading_list_id}"
    end

    # Library search for the list page's "add a book" box.
    get "/api/library" do
      content_type :json
      q = params["q"].to_s.strip
      return "[]" if q.length < 2
      on_list = params["list"] ? DB[:reading_list_items].where(reading_list_id: params["list"].to_i).select_map(:book_id) : []
      like = "%#{q}%"
      Book.where(Sequel.ilike(:title, like) | Sequel.ilike(:authors, like) | { isbn13: ISBN.normalize(q) || q })
          .order(Sequel.function(:lower, :title)).limit(12).all.map do |b|
        { id: b.id, title: b.display_title, authors: b.author_list.join(", "), year: b.year,
          cover: b.cover_src("M"), on_list: on_list.include?(b.id) }
      end.to_json
    end

    # --- public: shared reading lists -----------------------------------
    # Everything a stranger can see lives under /l/. When this app is
    # deployed behind a login, exempt this prefix and nothing else.

    get "/l/:token.json" do
      @list = ReadingList.first(share_token: params["token"]) or halt 404, "This list isn't shared."
      content_type :json
      JSON.pretty_generate(Booklog.list(@list, url: "#{request.base_url}/l/#{@list.share_token}"))
    end

    get "/l/:token" do
      @list = ReadingList.first(share_token: params["token"]) or halt 404, "This list isn't shared."
      erb :public_list, layout: :public_layout
    end

    # --- duplicates ------------------------------------------------------

    get "/duplicates" do
      @groups = Duplicates.groups
      erb :duplicates
    end

    post "/duplicates/merge" do
      ids = Array(params["ids"]).map(&:to_i)
      keeper = Book[params["keep"].to_i] or halt 400, "Pick a book to keep"
      others = Book.where(id: ids - [keeper.id]).all
      Duplicates.merge!(keeper, others)
      flash!("Merged #{others.size + 1} copies into #{keeper.display_title}.")
      redirect params["return_to"] == "book" ? "/books/#{keeper.id}" : "/duplicates"
    end

    post "/duplicates/dismiss" do
      Duplicates.dismiss!(Array(params["ids"]))
      flash!("Got it, those aren't duplicates.")
      redirect "/duplicates"
    end

    # --- add-by-search (typeahead) -------------------------------------

    get "/api/search" do
      content_type :json
      results = Lookup.search_books(params["q"])
      index = {}
      Book.select(:id, :title, :authors, :isbn13, :openlibrary_work, :goodreads_id).each do |b|
        Duplicates.keys_for(b).each { index[_1] = b.id }
      end
      results.each do |r|
        probe = Book.new(r.slice(:title, :authors, :isbn13, :openlibrary_work))
        id = Duplicates.keys_for(probe).lazy.map { index[_1] }.find(&:itself)
        r[:in_library] = id && "/books/#{id}"
      end
      results.to_json
    end

    post "/api/books" do
      content_type :json
      body = JSON.parse(request.body.read) rescue halt(400, { error: "bad JSON" }.to_json)
      res = Enricher.add_from_search(body.fetch("pick", {}), status: body["status"])
      { status: res[:status], message: res[:message], url: "/books/#{res[:book].id}" }.to_json
    rescue Sequel::ValidationFailed => e
      halt 422, { error: e.message }.to_json
    end

    # --- compare ---------------------------------------------------------

    get "/compare" do
      rated = Book.with_entries.exclude(Sequel[:ub][:rating] => nil)
      @books = Book.preload_entries(rated.where(Sequel.|({ Sequel.~(gr_avg_rating: nil) => true }, Sequel.~(ol_avg_rating: nil))).all)
      @books.sort_by! { -(_1.rating - _1.community_rating).abs }
      @unrated_community = rated.where(gr_avg_rating: nil, ol_avg_rating: nil).count
      erb :compare
    end

    # --- import / export ------------------------------------------------

    get "/import" do
      @enrich = Enricher.status
      @pending = Book.where(looked_up_at: nil).count
      @placeholders = Enricher.placeholders.count
      @google_key = !ENV["GOOGLE_BOOKS_API_KEY"].to_s.empty?
      @duplicates = Duplicates.count
      erb :import
    end

    post "/import" do
      file = params["file"] or halt 400, "No file"
      data = file[:tempfile].read
      @result = Enricher.import(data)
      flash!(@result.to_s)
      @result.errors.first(5).each { warn _1 }
      redirect "/import"
    rescue ArgumentError, JSON::ParserError, CSV::MalformedCSVError => e
      flash!("Import failed: #{e.message}")
      redirect "/import"
    end

    post "/enrich" do
      Enricher.enrich_all_in_background(params["missing"] ? Enricher.placeholders : Book.where(looked_up_at: nil))
      redirect "/import"
    end

    get "/export.json" do
      attachment "books-#{Current.user.first_name.downcase}-#{Date.today}.booklog.json"
      content_type :json
      JSON.pretty_generate(Booklog.export(Book.preload_entries(Book.order(:id).eager(:borrows).all),
                                          name: "#{Current.user.first_name}'s books"))
    end

    get "/export.csv" do
      attachment "books-#{Current.user.first_name.downcase}-#{Date.today}.goodreads.csv"
      content_type "text/csv"
      Exporters::GoodreadsCsv.call(Book.preload_entries(Book.order(:id).all))
    end

    not_found { "Not found" }
  end
end
