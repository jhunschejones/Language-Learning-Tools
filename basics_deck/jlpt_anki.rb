
#!/usr/bin/env ruby
# frozen_string_literal: true

# JLPT vocabulary <-> AnkiConnect helper.
# Requires Ruby 3.0+ and the "yaml" and "json" standard libraries.
#
# Usage:
#   ruby jlpt_anki.rb --mode plan
#   ruby jlpt_anki.rb --mode apply
#
# PLAN mode performs searches and prompts, but never changes Anki or the
# source YAML. It appends decisions to the configured JSONL plan log.
#
# APPLY mode performs the chosen Anki operations and updates the YAML
# atomically after each successful assignment.

require "yaml"
require "json"
require "net/http"
require "uri"
require "optparse"
require "pp"
require "fileutils"
require "tempfile"
require "time"

DEFAULT_CONFIG = "./jlpt_anki_config.yml"

# ---------------------------------------------------------------------------
# Terminal colors
# ---------------------------------------------------------------------------

COLORS_ENABLED = STDOUT.tty? && ENV["NO_COLOR"].nil?

def colorize(text, color)
  return text.to_s unless COLORS_ENABLED

  codes = {
    red: 31,
    green: 32,
    yellow: 33,
    blue: 34,
    magenta: 35,
    cyan: 36,
    dim: 2,
    bold: 1
  }

  code = codes.fetch(color)
  "\e[#{code}m#{text}\e[0m"
end

def success(text)
  colorize(text, :green)
end

def warning(text)
  colorize(text, :yellow)
end

def error(text)
  colorize(text, :red)
end

def heading(text)
  colorize(text, :bold).then { |value| colorize(value, :cyan) }
end

def info(text)
  colorize(text, :blue)
end

def muted(text)
  colorize(text, :dim)
end

def highlight(text)
  colorize(text, :bold)
end

# ---------------------------------------------------------------------------
# AnkiConnect
# ---------------------------------------------------------------------------

class AnkiConnect
  def initialize(url)
    @uri = URI(url)
  end

  def invoke(action, params = {})
    request_body = { action: action, version: 6, params: params }
    http = Net::HTTP.new(@uri.host, @uri.port)
    http.use_ssl = (@uri.scheme == "https")
    http.open_timeout = 5
    http.read_timeout = 60

    response = http.post(
      @uri.request_uri,
      request_body.to_json,
      "Content-Type" => "application/json"
    )

    unless response.is_a?(Net::HTTPSuccess)
      raise "AnkiConnect HTTP error: #{response.code} #{response.message}"
    end

    parsed = JSON.parse(response.body)
    raise "AnkiConnect #{action} failed: #{parsed['error']}" unless parsed["error"].nil?

    parsed["result"]
  rescue JSON::ParserError => e
    raise "Invalid JSON from AnkiConnect: #{e.message}"
  rescue SocketError, Errno::ECONNREFUSED, Net::OpenTimeout, Net::ReadTimeout => e
    raise "Could not reach AnkiConnect at #{@uri}: #{e.message}"
  end
end

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def normalize_text(value)
  value.to_s
       .gsub(/<[^>]*>/, " ")
       .gsub(/&nbsp;/i, " ")
       .gsub(/&amp;/i, "&")
       .strip
end

def anki_query_escape(value)
  value.to_s.gsub("\\", "\\\\").gsub('"', '\"')
end

def search_query(note_type, field, term)
  note_filter = %(note:"#{anki_query_escape(note_type)}")
  field_search = %(#{anki_query_escape(field)}:"*#{anki_query_escape(term)}*")

  "#{note_filter} #{field_search}"
end

def append_plan_log(path, record)
  FileUtils.mkdir_p(File.dirname(path)) unless File.dirname(path) == "."

  File.open(path, "a:UTF-8") do |file|
    file.puts(JSON.generate(record))
  end
end

def atomic_yaml_write(path, data)
  dir = File.dirname(File.expand_path(path))

  Tempfile.create(["jlpt-vocab", ".yaml"], dir, encoding: "UTF-8") do |tmp|
    tmp.write(YAML.dump(data, line_width: -1))
    tmp.flush
    tmp.fsync
    File.rename(tmp.path, path)
  end
end

def prompt_choice(prompt, allowed)
  loop do
    print warning(prompt)
    answer = STDIN.gets
    return "q" if answer.nil?

    answer = answer.strip.downcase
    return answer if allowed.include?(answer)

    puts error("Please enter: #{allowed.join('/')}.")
  end
end

def note_browser_hint(note_id)
  "nid:#{note_id}"
end

def load_config(path)
  config = YAML.safe_load_file(path, permitted_classes: [], aliases: false)

  required = %w[
    yaml_file
    output_deck
    output_note_type
    output_fields
    target_note_types
    tags
  ]

  missing = required.reject { |key| config.key?(key) }
  raise "Missing config keys: #{missing.join(', ')}" unless missing.empty?

  unless config["target_note_types"].is_a?(Array) &&
         !config["target_note_types"].empty?
    raise "target_note_types must be a non-empty array"
  end

  unless config["output_fields"].is_a?(Hash) &&
         !config["output_fields"].empty?
    raise "output_fields must be a non-empty mapping"
  end

  config
end

# ---------------------------------------------------------------------------
# Command-line options
# ---------------------------------------------------------------------------

options = { mode: nil, config: DEFAULT_CONFIG }

OptionParser.new do |opts|
  opts.banner = "Usage: ruby jlpt_anki.rb --mode plan|apply [--config FILE]"

  opts.on("--mode MODE", %w[plan apply], "Execution mode: plan or apply") do |value|
    options[:mode] = value
  end

  opts.on("--config FILE", "Configuration YAML (default: #{DEFAULT_CONFIG})") do |value|
    options[:config] = value
  end
end.parse!

unless options[:mode]
  warn error("Please specify --mode plan or --mode apply.")
  exit 2
end

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

begin
  # Load configuration and vocabulary once.
  config = load_config(options[:config])
  yaml_path = config.fetch("yaml_file")

  raise "Vocabulary YAML not found: #{yaml_path}" unless File.file?(yaml_path)

  vocabulary_data = YAML.safe_load_file(
    yaml_path,
    permitted_classes: [],
    aliases: false
  )

  words = vocabulary_data.fetch("vocabulary")

  mode = options[:mode]
  plan_log = config.fetch("plan_log", "jlpt_anki_plan.jsonl")
  anki = AnkiConnect.new(
    config.fetch("anki_connect_url", "http://127.0.0.1:8765")
  )

  puts heading("JLPT Anki Helper")
  puts "#{highlight('Mode:')} #{mode == 'apply' ? warning(mode.upcase) : info(mode.upcase)}"
  puts "#{highlight('Vocabulary entries:')} #{words.length}"
  puts "#{highlight('YAML:')} #{muted(yaml_path)}"
  puts "#{highlight('Plan log:')} #{muted(plan_log)}"
  puts

  # Validate Anki note types and fields before processing entries.
  available_models = anki.invoke("modelNames")

  target_models = config.fetch("target_note_types").map do |target|
    target.fetch("name")
  end

  required_models = (
    target_models + [config.fetch("output_note_type")]
  ).uniq

  missing_models = required_models - available_models

  unless missing_models.empty?
    raise "Anki note type(s) not found: #{missing_models.join(', ')}"
  end

  config.fetch("target_note_types").each do |target|
    model_fields = anki.invoke(
      "modelFieldNames",
      modelName: target.fetch("name")
    )

    missing_fields = target.fetch("fields") - model_fields

    unless missing_fields.empty?
      raise "Field(s) not found in #{target['name']}: #{missing_fields.join(', ')}"
    end
  end

  output_model_fields = anki.invoke(
    "modelFieldNames",
    modelName: config.fetch("output_note_type")
  )

  missing_output_fields =
    config.fetch("output_fields").keys - output_model_fields

  unless missing_output_fields.empty?
    raise "Output field(s) not found in #{config['output_note_type']}: #{missing_output_fields.join(', ')}"
  end

  missing_yaml_fields =
    config.fetch("output_fields").values.uniq - (words.first || {}).keys

  unless missing_yaml_fields.empty?
    raise "Output mapping references YAML field(s) that do not exist: #{missing_yaml_fields.join(', ')}"
  end

  anki.invoke("createDeck", deck: config.fetch("output_deck")) if mode == "apply"

  words.each_with_index do |word, index|
    # Skip entries that already have an assigned note.
    next unless word["note_id"].nil?

    term = word["usually_kana"] ? word.fetch("reading") : word.fetch("kanji")

    puts
    puts heading("[#{index + 1}/#{words.length}] #{word['kanji']} (#{word['reading']})")
    puts muted("Level: #{word['level']}")
    puts info("Search term: #{term}")

    matches = []

    config.fetch("target_note_types").each do |target|
      note_type = target.fetch("name")

      target.fetch("fields").each do |field|
        ids = anki.invoke(
          "findNotes",
          query: search_query(note_type, field, term)
        )

        next if ids.nil? || ids.empty?

        infos = anki.invoke("notesInfo", notes: ids)

        infos.each do |info|
          actual_fields = info.fetch("fields", {})
          field_value = actual_fields.dig(field, "value").to_s

          next unless normalize_text(field_value).include?(normalize_text(term))

          matches << {
            "note_id" => info.fetch("noteId"),
            "note_type" => info["modelName"],
            "matched_field" => field,
            "fields" => actual_fields.transform_values { |value| value["value"] },
            "tags" => info["tags"] || []
          }
        end
      end
    end

    matches.uniq! { |match| match["note_id"] }
    matches.sort_by! { |match| match["note_id"].to_i }

    chosen_note = nil
    skipped_note_ids = []

    matches.each_with_index do |match, match_index|
      puts
      puts heading("Match #{match_index + 1}/#{matches.length}")
      puts info("Anki Browser search: #{note_browser_hint(match['note_id'])}")
      pp(match)

      choice = prompt_choice(
        "Use this existing note? [y]es / [n]o (next match) / [q]uit: ",
        %w[y n q]
      )

      if choice == "q"
        puts muted("Stopped by user.")
        exit 0
      elsif choice == "y"
        note_id = match["note_id"].to_s

        # Look directly in the in-memory vocabulary array.
        existing_assignments = words.each_with_index.filter_map do |existing_word, existing_index|
          next if existing_index == index
          next unless existing_word["note_id"].to_s == note_id

          {
            "index" => existing_index,
            "word" => existing_word
          }
        end

        unless existing_assignments.empty?
          puts
          puts warning("WARNING: This note is already assigned to:")

          existing_assignments.each do |assignment|
            existing_word = assignment["word"]

            puts "  #{colorize(existing_word['kanji'], :cyan)} (#{existing_word['reading']}) — #{muted(existing_word['level'])}"
          end

          reuse_choice = prompt_choice(
            "Reuse this note for the current word too? [y]es / [n]o (next match) / [q]uit: ",
            %w[y n q]
          )

          if reuse_choice == "q"
            puts muted("Stopped by user.")
            exit 0
          elsif reuse_choice == "n"
            skipped_note_ids << match["note_id"]
            next
          end
        end

        chosen_note = match
        break
      else
        skipped_note_ids << match["note_id"]
      end
    end

    action = chosen_note ? "use_existing" : "create_placeholder"

    record = {
      "timestamp" => Time.now.utc.iso8601,
      "mode" => mode,
      "index" => index,
      "kanji" => word["kanji"],
      "reading" => word["reading"],
      "level" => word["level"],
      "search_term" => term,
      "action" => action,
      "selected_note_id" => chosen_note && chosen_note["note_id"],
      "skipped_note_ids" => skipped_note_ids,
      "matches_seen" => matches.map { |match| match["note_id"] }
    }

    if chosen_note
      note_id = chosen_note.fetch("note_id")

      # Update in memory in both modes so later words can see this assignment.
      word["note_id"] = note_id

      if mode == "apply"
        card_ids = anki.invoke(
          "findCards",
          query: "nid:#{note_id}"
        )

        if card_ids.nil? || card_ids.empty?
          raise "No cards found for note #{note_id}"
        end

        anki.invoke(
          "changeDeck",
          cards: card_ids,
          deck: config.fetch("output_deck")
        )

        anki.invoke(
          "addTags",
          notes: [note_id],
          tags: config.fetch("tags").fetch("chosen")
        )

        atomic_yaml_write(yaml_path, vocabulary_data)

        puts success("Moved note #{note_id} to #{config['output_deck']} and updated YAML.")
      else
        puts info("PLAN: would move note #{note_id}, add tag #{config['tags']['chosen']}, and set note_id.")
      end
    else
      output_fields = {}

      config.fetch("output_fields").each do |anki_field, yaml_field|
        output_fields[anki_field] = word.fetch(yaml_field).to_s
      end

      if mode == "apply"
        note_id = anki.invoke(
          "addNote",
          note: {
            deckName: config.fetch("output_deck"),
            modelName: config.fetch("output_note_type"),
            fields: output_fields,
            tags: [config.fetch("tags").fetch("placeholder")]
          }
        )

        if note_id.nil?
          raise "AnkiConnect did not return a note ID for the new note."
        end

        word["note_id"] = note_id
        atomic_yaml_write(yaml_path, vocabulary_data)

        puts success("Created placeholder note #{note_id} and updated YAML.")
      else
        puts heading("PLAN: would create note:")
        pp(
          "deck" => config.fetch("output_deck"),
          "note_type" => config.fetch("output_note_type"),
          "fields" => output_fields,
          "tags" => [config.fetch("tags").fetch("placeholder")]
        )
      end
    end

    append_plan_log(plan_log, record)
  end

  puts
  puts success("Finished.")

rescue KeyError => e
  warn error("Configuration or YAML is missing a required key: #{e.message}")
  exit 1

rescue StandardError => e
  warn
  warn error("ERROR: #{e.class}: #{e.message}")
  exit 1
end
