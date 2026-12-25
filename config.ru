require_relative "app"
Shelf::Backup.start_daily! if ENV["SHELF_DAILY_BACKUP"]
run Shelf::App
