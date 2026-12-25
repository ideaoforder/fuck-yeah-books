require "openssl"
require "securerandom"
require "base64"

module Shelf
  # Who's making this request. Per-thread, set by the app's before filter;
  # Book's personal fields (status, rating, review, reads…) read through it.
  module Current
    def self.user = Thread.current[:shelf_user]
    def self.user=(u)
      Thread.current[:shelf_user] = u
    end

    def self.as(user)
      prev = user()
      self.user = user
      yield
    ensure
      self.user = prev
    end
  end

  # scrypt from Ruby's OpenSSL (no native gem to build on the server).
  # Stored as "scrypt$<log2 N>$<r>$<p>$<salt>$<hash>", so the cost can be
  # raised later without breaking existing passwords.
  module Password
    COST = Integer(ENV.fetch("SHELF_SCRYPT_LOG_N", "15")) # 2^15 × r=8 ≈ 32 MB, ~0.1 s
    R = 8
    P = 1
    LEN = 32

    module_function

    def create(password)
      salt = SecureRandom.bytes(16)
      hash = OpenSSL::KDF.scrypt(password, salt: salt, N: 2**COST, r: R, p: P, length: LEN)
      ["scrypt", COST, R, P, Base64.strict_encode64(salt), Base64.strict_encode64(hash)].join("$")
    end

    def verify(password, digest)
      kind, n, r, p, salt, hash = digest.to_s.split("$")
      return false unless kind == "scrypt" && hash
      expected = Base64.strict_decode64(hash)
      actual = OpenSSL::KDF.scrypt(password.to_s, salt: Base64.strict_decode64(salt), N: 2**n.to_i, r: r.to_i,
                                                  p: p.to_i, length: expected.bytesize)
      OpenSSL.fixed_length_secure_compare(actual, expected)
    rescue ArgumentError
      false
    end
  end

  class User < Sequel::Model(DB[:users])
    plugin :timestamps, update_on_create: true
    plugin :validation_helpers

    MIN_PASSWORD = 8

    one_to_many :user_books, class: "Shelf::UserBook"
    one_to_many :reading_lists, class: "Shelf::ReadingList"

    # The pre-accounts data owner, created by migration 007.
    def self.placeholder = first(email: nil, password_digest: nil)

    def self.authenticate(email, password)
      u = first(email: email.to_s.strip.downcase)
      u if u&.password_digest && Password.verify(password, u.password_digest)
    end

    def password=(pw)
      @password_too_short = pw.to_s.length < MIN_PASSWORD
      self.password_digest = Password.create(pw.to_s)
    end

    def before_validation
      self.email = email.strip.downcase if email
      super
    end

    def validate
      super
      validates_presence :name
      validates_format(/\A[^@\s]+@[^@\s]+\z/, :email, message: "doesn't look like an email") if email
      validates_unique(:email) if email
      errors.add(:password, "must be at least #{MIN_PASSWORD} characters") if @password_too_short
    end

    def first_name = name.to_s.split.first
  end
end
