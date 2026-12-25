require "securerandom"

module Shelf
  # An ordered list of books with optional per-book notes, shareable by an
  # unguessable link (/l/<token>). Sharing is off until you turn it on, and
  # regenerating the token kills the old link.
  class ReadingList < Sequel::Model(DB[:reading_lists])
    plugin :timestamps, update_on_create: true
    plugin :validation_helpers

    one_to_many :items, class: "Shelf::ReadingListItem", order: :position
    many_to_one :user, class: "Shelf::User"

    def owned_by?(u) = u && user_id == u.id

    # The owner's rating for a book on this list (for the shared page).
    def rating_for(book) = book.entry_for(user)&.rating

    def validate
      super
      validates_presence :name
    end

    def shared? = !share_token.nil?

    def share!
      update(share_token: SecureRandom.urlsafe_base64(12)) # 16 chars, ~96 bits
    end

    def unshare! = update(share_token: nil)

    def books = items.map(&:book)

    def include?(book) = items_dataset.where(book_id: book.id).any?

    # => the item, or nil if the book was already on the list
    def add!(book, note: nil)
      return nil if include?(book)
      pos = (items_dataset.max(:position) || 0) + 1
      add_item(book_id: book.id, position: pos, note: note.to_s.strip.empty? ? nil : note.strip)
    end

    # dir: "up", "down", "top", "bottom"
    def move!(item, dir)
      list = items.to_a
      i = list.index { _1.id == item.id } or return
      j = { "up" => i - 1, "down" => i + 1, "top" => 0, "bottom" => list.size - 1 }.fetch(dir, i).clamp(0, list.size - 1)
      return if i == j
      list.insert(j, list.delete_at(i))
      DB.transaction { list.each_with_index { |it, n| it.this.update(position: n + 1) } }
      refresh
    end
  end

  class ReadingListItem < Sequel::Model(DB[:reading_list_items])
    many_to_one :list, class: "Shelf::ReadingList", key: :reading_list_id
    many_to_one :book, class: "Shelf::Book"
  end

  class Book
    many_to_many :reading_lists, class: "Shelf::ReadingList", join_table: :reading_list_items,
                                 left_key: :book_id, right_key: :reading_list_id
  end
end
