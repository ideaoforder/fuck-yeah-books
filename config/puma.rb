# One process on purpose: login throttling and background metadata lookups
# keep their state in memory. Threads are plenty for a household.
port ENV.fetch("PORT", 3000)
threads 3, 5
workers 0
environment ENV.fetch("APP_ENV", "development")
