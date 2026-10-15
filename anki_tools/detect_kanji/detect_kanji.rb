require "net/http"
require "json"
require "yaml"
require "set"

# ==========================================
# CONFIGURATION
# ==========================================
ANKI_URL          = "http://127.0.0.1:8765"
YAML_FILE_PATH    = "kanji_skip_list.yml"

TARGET_DECK       = "Japanese 2026"
TARGET_CARD_TYPES = ["Japanese 2022 Word Card", "Japanese 2022 Sentence Card", "Japanese 2026 Word Note"]
TARGET_CARD_FIELD = "Kanji Diagram Source"

KANJI_CARD_TYPE   = "Japanese Kanji Note"
KANJI_CARD_FIELD  = "Kanji Diagram Source"

# ==========================================
# ANKICONNECT HELPER
# ==========================================
def anki_request(action, **params)
  uri = URI(ANKI_URL)
  req = Net::HTTP::Post.new(uri, "Content-Type" => "application/json")
  req.body = { action: action, version: 6, params: params }.to_json

  res = Net::HTTP.start(uri.hostname, uri.port) { |http| http.request(req) }
  parsed = JSON.parse(res.body)

  raise "AnkiConnect Error: #{parsed['error']}" if parsed["error"]

  parsed["result"]
rescue Errno::ECONNREFUSED
  puts "Error: Could not connect to AnkiConnect at #{ANKI_URL}."
  puts "Make sure Anki is open and the AnkiConnect add-on is installed."
  exit 1
end

# Load or initialize the skip list YAML file
def load_skip_list
  return Set.new unless File.exist?(YAML_FILE_PATH)

  data = YAML.load_file(YAML_FILE_PATH) || []
  Set.new(data)
end

def save_skip_list(skip_list)
  File.write(YAML_FILE_PATH, skip_list.to_a.sort.to_yaml)
end

# ==========================================
# MAIN EXECUTION
# ==========================================
puts "Connecting to AnkiConnect..."

# 1. Get all target note IDs and details across multiple note types
note_types_query = TARGET_CARD_TYPES.map { |type| %Q(note:"#{type}") }.join(" OR ")
target_query     = %Q(deck:"#{TARGET_DECK}" (#{note_types_query}))

target_note_ids  = anki_request(:findNotes, query: target_query)

if target_note_ids.empty?
  puts "No notes found for query: #{target_query}"
  exit
end

target_notes = anki_request(:notesInfo, notes: target_note_ids)

# Extract all unique Kanji from the TARGET_CARD_FIELD text
target_kanji = Set.new
target_notes.each do |note|
  field_text = note.dig("fields", TARGET_CARD_FIELD, "value") || ""
  field_text.scan(/\p{Han}/).each { |kanji| target_kanji.add(kanji) }
end

puts "Found #{target_kanji.size} unique kanji in deck '#{TARGET_DECK}'."

# 2. Get all existing Kanji cards and map each kanji -> { deck_name, note_id }
kanji_query = %Q(note:"#{KANJI_CARD_TYPE}")
existing_kanji_ids = anki_request(:findNotes, query: kanji_query)

kanji_info_map = {} # Maps kanji -> { deck: "...", note_id: 12345 }
if existing_kanji_ids.any?
  kanji_notes = anki_request(:notesInfo, notes: existing_kanji_ids)

  # Fetch corresponding card details to get deck names
  cards_info = anki_request(:cardsInfo, cards: existing_kanji_ids)
  card_deck_lookup = cards_info.each_with_object({}) do |card, hash|
    hash[card["note"]] = card["deckName"]
  end

  kanji_notes.each do |note|
    val = note.dig("fields", KANJI_CARD_FIELD, "value")&.strip
    next if val.nil? || val.empty?

    note_id   = note["noteId"]
    deck_name = card_deck_lookup[note_id] || "Unknown Deck"

    # Store info (prioritize target deck if it exists in multiple places)
    if !kanji_info_map.key?(val) || deck_name == TARGET_DECK
      kanji_info_map[val] = { deck: deck_name, note_id: note_id }
    end
  end
end

puts "Found #{kanji_info_map.size} existing kanji cards across all decks."

# 3. Load skip list
skip_list = load_skip_list
puts "Loaded #{skip_list.size} kanji from #{YAML_FILE_PATH} to skip."

# 4. Filter kanji:
# - Completely covered in TARGET_DECK -> drop from review
# - Marked as skip -> drop from review
# - Missing from TARGET_DECK -> review list
kanji_to_review = target_kanji.reject do |kanji|
  skip_list.include?(kanji) || kanji_info_map.dig(kanji, :deck) == TARGET_DECK
end

if kanji_to_review.empty?
  puts "\nAll kanji in '#{TARGET_DECK}' are already in your target deck or marked as skipped!"
  exit
end

puts "\n=========================================="
puts "  Kanji Review List (#{kanji_to_review.size} needing attention)"
puts "=========================================="

# 5. Display findings and offer search query strings
kanji_to_review.each_with_index do |kanji, idx|
  info = kanji_info_map[kanji]

  puts "\n[#{idx + 1}/#{kanji_to_review.size}] Kanji: #{kanji}"

  if info
    deck_name = info[:deck]
    note_id   = info[:note_id]

    puts "  Status     : Found in existing deck -> '#{deck_name}'"
    puts "  Anki Search: nid:#{note_id}"
    puts "  Alt Search : deck:\"#{deck_name}\" note:\"#{KANJI_CARD_TYPE}\" \"#{KANJI_CARD_FIELD}:#{kanji}\""
  else
    puts "  Status     : Not found in any Anki deck"
    puts "  Anki Search: deck:\"#{TARGET_DECK}\" \"#{TARGET_CARD_FIELD}:*#{kanji}*\""
  end

  print "  Skip this kanji in the future? (y/N): "

  input = $stdin.gets&.strip&.downcase
  if input == "y"
    skip_list.add(kanji)
    save_skip_list(skip_list)
    puts "  Added '#{kanji}' to #{YAML_FILE_PATH}."
  else
    puts "  Keeping '#{kanji}' on your to-learn list."
  end
end

puts "\nFinished processing! Updated skip list saved to #{YAML_FILE_PATH}."
