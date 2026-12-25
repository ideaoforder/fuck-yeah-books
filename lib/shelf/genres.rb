module Shelf
  # Open Library "subjects" are a noisy mix of genres, places, people, awards
  # and list names; Google Books gives one "Fiction / Literary"-style category.
  # Both are mapped onto this fixed vocabulary so filters stay usable.
  #
  # Order matters: more specific genres first. A book keeps at most MAX of
  # them, and the generic Fiction/Nonfiction only when nothing specific matched.
  module Genres
    MAX = 4

    # [name, pattern, nonfiction_only]. Nonfiction-only genres ignore any
    # subject that also says "fiction", so "New York (N.Y.) -- History --
    # Fiction" doesn't make a novel History.
    RULES = [
      ["Science Fiction",    /science.?fiction|\bsci-?fi\b|dystopi|space opera|cyberpunk/i, false],
      ["Fantasy",            /fantasy|\bmagic\b|dragons|wizards/i, false],
      ["Horror",             /horror|ghost stor|supernatural fiction|vampires/i, false],
      ["Mystery",            /myster|detective|crime fiction|whodunit/i, false],
      ["Thriller",           /thriller|suspense|espionage|spy stor/i, false],
      ["Romance",            /romance|love stor/i, false],
      ["Historical Fiction", /historical (fiction|novel)|fiction \/ historical/i, false],
      ["Literary Fiction",   /literary fiction|fiction \/ literary/i, false],
      ["Graphic Novels",     /graphic novel|comic|manga/i, false],
      ["Poetry",             /poetry|poems|\bverse\b/i, false],
      ["Drama",              /\bdrama\b|\bplays\b|playwright/i, false],
      ["Short Stories",      /short stor/i, false],
      ["Classics",           /\bclassics?\b|classic literature/i, false],
      ["Humor",              /humou?r|comedy|satire/i, false],
      ["Children's",         /juvenile|children|picture books|board books/i, false],
      ["Young Adult",        /young adult|\bteen/i, false],
      ["Biography",          /biograph/i, true],
      ["Memoir",             /memoir/i, true],
      ["True Crime",         /true crime|murder.{0,20}case|criminal investigation/i, true],
      ["History",            /\bhistory\b|world war|civil war|antiquit/i, true],
      ["Science",            /\bscience\b|physics|biology|chemistry|astronom|evolution|mathemat/i, true],
      ["Nature",             /natural history|ecology|environment|wildlife|nature study/i, true],
      ["Philosophy",         /philosoph/i, true],
      ["Religion",           /religio|theology|spiritual|bible|buddhis|christian/i, true],
      ["Psychology",         /psycholog/i, true],
      ["Politics",           /politic|government|social science|sociology/i, true],
      ["Economics",          /economic|business|finance|management/i, true],
      ["Essays",             /essays/i, true],
      ["Art",                /\bart\b|\barts\b|painting|photograph|architecture|\bdesign\b/i, true],
      ["Music",              /\bmusic|musicians/i, true],
      ["Travel",             /travel/i, true],
      ["Cooking",            /cook|recipes|\bfood\b/i, true],
      ["Self-Help",          /self-help|self help|personal growth|self-improvement/i, true],
      ["Technology",         /computer|programming|technology|software|engineering/i, true]
    ].freeze

    FICTION    = /fiction|\bnovels?\b|stories|literature/i
    NONFICTION = /nonfiction|non-fiction/i
    # Subjects that look like genres but are just shelf/list noise.
    NOISE = /\Anyt:|bestseller|award|accessible book|protected daisy|in library|large type|open library staff|reading level|lending library|history and criticism|criticism and interpretation/i

    LIST = (RULES.map(&:first) + %w[Fiction Nonfiction]).freeze

    module_function

    # subjects: strings from Open Library subjects and/or Google categories.
    # => ["Science Fiction", "Classics"] (at most MAX), or [] when nothing maps.
    def from(subjects)
      subjects = Array(subjects).map { _1.to_s.strip }.reject { _1.empty? || _1.match?(NOISE) }
      return [] if subjects.empty?

      plain = subjects.reject { _1.match?(FICTION) }
      found = RULES.filter_map { |name, re, nf_only| name if (nf_only ? plain : subjects).any? { _1.match?(re) } }
      found.delete("Fantasy") if found.include?("Science Fiction") && subjects.none? { _1.match?(/fantasy/i) }
      return found.first(MAX) if found.any?

      if subjects.any? { _1.match?(NONFICTION) } then ["Nonfiction"]
      elsif subjects.any? { _1.match?(FICTION) } then ["Fiction"]
      else []
      end
    end

    # Normalizes a user-typed "sci-fi,  Mystery ,mystery" list: trims, dedupes
    # case-insensitively, keeps the user's own spelling of anything new.
    def normalize_list(str)
      seen = {}
      str.to_s.split(",").map(&:strip).reject(&:empty?).each { seen[_1.downcase] ||= _1 }
      seen.values.join(", ").then { _1.empty? ? nil : _1 }
    end
  end
end
