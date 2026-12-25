Sequel.migration do
  change do
    alter_table(:books) do
      add_column :genres, String          # comma-separated, from Shelf::Genres::LIST (or your own)
      add_column :original_year, Integer  # first publication of the work, not this edition
    end
  end
end
