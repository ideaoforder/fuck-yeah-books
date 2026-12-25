# Two (or more) readers, one shared library.
#
# Shared, on books: edition details, cover, genres, tags, owned, loans.
# Per person, in user_books: status, rating, review, reviewed_on, notes.
# Per person: reads (dates), and reading lists (owner).
#
# Existing personal data is moved onto a placeholder user ("Owner", no email or
# password). The first account created with `bin/user add` claims it.
Sequel.migration do
  up do
    create_table(:users) do
      primary_key :id
      String :name, null: false
      String :email, unique: true        # nil only for the unclaimed placeholder
      String :password_digest
      DateTime :created_at
      DateTime :updated_at
    end

    create_table(:user_books) do
      primary_key :id
      foreign_key :user_id, :users, null: false, on_delete: :cascade
      foreign_key :book_id, :books, null: false, on_delete: :cascade, index: true
      String :status
      Float :rating
      String :review, text: true
      Date :reviewed_on
      String :notes, text: true
      DateTime :created_at
      DateTime :updated_at
      index %i[user_id book_id], unique: true
    end

    alter_table(:reads) { add_foreign_key :user_id, :users, on_delete: :cascade }
    alter_table(:reading_lists) { add_foreign_key :user_id, :users, on_delete: :cascade }

    if from(:books).count.positive? || from(:reading_lists).count.positive?
      now = Time.now
      uid = from(:users).insert(name: "Owner", created_at: now, updated_at: now)
      cols = %i[status rating review reviewed_on notes]
      from(:user_books).insert(
        %i[user_id book_id created_at updated_at] + cols,
        from(:books).select(Sequel.cast(uid, Integer), :id, Sequel.cast(now, DateTime), Sequel.cast(now, DateTime), *cols)
      )
      from(:reads).update(user_id: uid)
      from(:reading_lists).update(user_id: uid)
    end

    alter_table(:books) do
      %i[status rating review reviewed_on notes].each { drop_column _1 }
    end
  end

  down do
    raise Sequel::Error, "007 moves personal data per user and can't be rolled back automatically. Restore a backup instead."
  end
end
