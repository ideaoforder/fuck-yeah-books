require "fileutils"

module Shelf
  # Consistent SQLite snapshots via VACUUM INTO (safe while the app runs),
  # written next to the database in backups/, keeping the newest KEEP.
  module Backup
    KEEP = 14

    module_function

    def dir = File.join(File.dirname(DB.opts[:database].to_s), "backups")

    # => path of the new snapshot, or nil for an in-memory database
    def run!(label: Time.now.strftime("%Y%m%d-%H%M%S"))
      return nil if DB.opts[:database].to_s.empty? || DB.opts[:database] == ":memory:"
      FileUtils.mkdir_p(dir)
      path = File.join(dir, "shelf-#{label}.sqlite3")
      return path if File.exist?(path)
      DB.run("VACUUM INTO #{DB.literal(path)}")
      prune!
      path
    end

    def prune!
      Dir[File.join(dir, "shelf-*.sqlite3")].sort.reverse.drop(KEEP).each { File.delete(_1) }
    end

    # Once a day, a little after 3am server time. Started from config.ru when
    # SHELF_DAILY_BACKUP is set (production). The label is the date, so two
    # containers running during a deploy don't make two copies.
    def start_daily!
      Thread.new do
        loop do
          now = Time.now
          nxt = Time.new(now.year, now.month, now.day, 3, 17) + (now.hour >= 3 ? 86_400 : 0)
          sleep [nxt - now, 60].max
          begin
            path = run!(label: Time.now.strftime("%Y%m%d"))
            warn "[backup] #{path}"
          rescue StandardError => e
            warn "[backup] failed: #{e.class}: #{e.message}"
          end
        end
      end
    end
  end
end
