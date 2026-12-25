Sequel.migration do
  change do
    create_table(:reading_lists) do
      primary_key :id
      String :name, null: false
      String :description, text: true
      String :share_token, unique: true      # nil = not shared
      TrueClass :show_ratings, null: false, default: false
      DateTime :created_at
      DateTime :updated_at
    end

    create_table(:reading_list_items) do
      primary_key :id
      foreign_key :reading_list_id, :reading_lists, null: false, on_delete: :cascade
      foreign_key :book_id, :books, null: false, on_delete: :cascade
      Integer :position, null: false
      String :note
      index %i[reading_list_id book_id], unique: true
    end
  end
end
