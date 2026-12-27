#!/usr/bin/env ruby
# frozen_string_literal: true

# JLPT vocabulary <-> AnkiConnect helper.
# Requires Ruby 3.0+ and the "yaml" and "json" standard libraries.
#
# Usage:
#   ruby jlpt_anki.rb --mode plan
#   ruby jlpt_anki.rb --mode apply
#
# PLAN mode performs searches and prompts, but never changes Anki or the source
# YAML. It appends decisions to the configured JSONL plan log.
# APPLY mode performs the chosen Anki operations and updates the YAML atomically.

require "yaml"
require "json"
require "net/http"
require "uri"
require "optparse"
require "pp"
require "fileutils"
require "tempfile"
require "time"

DEFAULT_CONFIG = "jlpt_anki_config.yml"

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
    raise "AnkiConnect HTTP error: #{response.code} #{response.message}" unless response.is_a?(Net::HTTPSuccess)

    parsed = JSON.parse(response.body)
    raise "AnkiConnect #{action} failed: #{parsed['error']}" unless parsed["error"].nil?

    parsed["result"]
  rescue JSON::ParserError => e
    raise "Invalid JSON from AnkiConnect: #{e.message}"
  rescue SocketError, Errno::ECONNREFUSED, Net::OpenTimeout, Net::ReadTimeout => e
    raise "Could not reach AnkiConnect at #{@uri}: #{e.message}"
  end
end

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
  # Anki search syntax: note:NoteType field:FieldName:value
  # Search results are subsequently checked against the actual note field.
  %(note:"#{anki_query_escape(note_type)}" field:"#{anki_query_escape(field)}":#{anki_query_escape(term)})
end

def append_plan_log(path, record)
  FileUtils.mkdir_p(File.dirname(path)) unless File.dirname(path) == "."
  File.open(path, "a:UTF-8") { |f| f.puts(JSON.generate(record)) }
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
    print prompt
    answer = STDIN.gets
    return "q" if answer.nil?

    answer = answer.strip.downcase
    return answer if allowed.include?(answer)

    puts "Please enter: #{allowed.join('/')}."
  end
end

def note_browser_hint(note_id)
  # Anki's browser search syntax; paste this into the Anki Browse search bar.
  "nid:#{note_id}"
end

def load_config(path)
  config = YAML.safe_load_file(path, permitted_classes: [], aliases: false)
  required = %w[yaml_file output_deck output_note_type output_fields target_note_types tags]
  missing = required.reject { |key| config.key?(key) }
  raise "Missing config keys: #{missing.join(', ')}" unless missing.empty?
  raise "target_note_types must be a non-empty array" unless config["target_note_types"].is_a?(Array) && !config["target_note_types"].empty?
  raise "output_fields must be a non-empty mapping" unless config["output_fields"].is_a?(Hash) && !config["output_fields"].empty?

  config
end

options = { mode: nil, config: DEFAULT_CONFIG }
OptionParser.new do |opts|
  opts.banner = "Usage: ruby jlpt_anki.rb --mode plan|apply [--config FILE]"
  opts.on("--mode MODE", %w[plan apply], "Execution mode: plan or apply") { |v| options[:mode] = v }
  opts.on("--config FILE", "Configuration YAML (default: #{DEFAULT_CONFIG})") { |v| options[:config] = v }
end.parse!

unless options[:mode]
  warn "Please specify --mode plan or --mode apply."
  exit 2
end

begin
  config = load_config(options[:config])
  yaml_path = config.fetch("yaml_file")
  raise "Vocabulary YAML not found: #{yaml_path}" unless File.file?(yaml_path)

  vocabulary_data = YAML.safe_load_file(yaml_path, permitted_classes: [], aliases: false)
  words = vocabulary_data.fetch("vocabulary")
  mode = options[:mode]
  plan_log = config.fetch("plan_log", "jlpt_anki_plan.jsonl")
  anki = AnkiConnect.new(config.fetch("anki_connect_url", "http://127.0.0.1:8765"))

  puts "Mode: #{mode.upcase}"
  puts "Vocabulary entries: #{words.length}"
  puts "YAML: #{yaml_path}"
  puts "Plan log: #{plan_log}"
  puts

  # Fail early on misspelled note types/field names instead of discovering
  # configuration mistakes halfway through a long interactive run.
  available_models = anki.invoke("modelNames")
  target_models = config.fetch("target_note_types").map { |t| t.fetch("name") }
  required_models = (target_models + [config.fetch("output_note_type")]).uniq
  missing_models = required_models - available_models
  raise "Anki note type(s) not found: #{missing_models.join(', ')}" unless missing_models.empty?

  config.fetch("target_note_types").each do |target|
    model_fields = anki.invoke("modelFieldNames", modelName: target.fetch("name"))
    missing_fields = target.fetch("fields") - model_fields
    unless missing_fields.empty?
      raise "Field(s) not found in #{target['name']}: #{missing_fields.join(', ')}"
    end
  end

  output_model_fields = anki.invoke("modelFieldNames", modelName: config.fetch("output_note_type"))
  missing_output_fields = config.fetch("output_fields").keys - output_model_fields
  unless missing_output_fields.empty?
    raise "Output field(s) not found in #{config['output_note_type']}: #{missing_output_fields.join(', ')}"
  end

  missing_yaml_fields = config.fetch("output_fields").values.uniq - (words.first || {}).keys
  unless missing_yaml_fields.empty?
    raise "Output mapping references YAML field(s) that do not exist: #{missing_yaml_fields.join(', ')}"
  end

  if mode == "apply"
    anki.invoke("createDeck", deck: config.fetch("output_deck"))
  end

  words.each_with_index do |word, index|
    next unless word["note_id"].nil?

    term = word["usually_kana"] ? word.fetch("reading") : word.fetch("kanji")
    puts "\n[#{index + 1}/#{words.length}] #{word['kanji']} (#{word['reading']}) — #{word['level']}"
    puts "Search term: #{term}"

    matches = []
    config.fetch("target_note_types").each do |target|
      note_type = target.fetch("name")
      target.fetch("fields").each do |field|
        ids = anki.invoke("findNotes", query: search_query(note_type, field, term))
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
            "fields" => actual_fields.transform_values { |v| v["value"] },
            "tags" => info["tags"] || []
          }
        end
      end
    end
    matches.uniq! { |m| m["note_id"] }

    chosen_note = nil
    skipped_note_ids = []
    matches.each_with_index do |match, match_index|
      puts "\nMatch #{match_index + 1}/#{matches.length}"
      puts "Anki Browser search: #{note_browser_hint(match['note_id'])}"
      pp(match)
      choice = prompt_choice("Use this existing note? [y]es / [n]o (next match) / [q]uit: ", %w[y n q])
      if choice == "q"
        puts "Stopped by user."
        exit 0
      elsif choice == "y"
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
      "matches_seen" => matches.map { |m| m["note_id"] }
    }

    if chosen_note
      note_id = chosen_note.fetch("note_id")
      if mode == "apply"
        card_ids = anki.invoke("findCards", query: "nid:#{note_id}")
        raise "No cards found for note #{note_id}" if card_ids.nil? || card_ids.empty?

        anki.invoke("changeDeck", cards: card_ids, deck: config.fetch("output_deck"))
        anki.invoke("addTags", notes: [note_id], tags: config.fetch("tags").fetch("chosen"))
        word["note_id"] = note_id
        atomic_yaml_write(yaml_path, vocabulary_data)
        puts "Moved note #{note_id} to #{config['output_deck']} and updated YAML."
      else
        puts "PLAN: would move note #{note_id}, add tag #{config['tags']['chosen']}, and set note_id."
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
        raise "AnkiConnect did not return a note ID for the new note." if note_id.nil?

        word["note_id"] = note_id
        atomic_yaml_write(yaml_path, vocabulary_data)
        puts "Created placeholder note #{note_id} and updated YAML."
      else
        puts "PLAN: would create note:"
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

  puts "\nFinished."
rescue KeyError => e
  warn "Configuration or YAML is missing a required key: #{e.message}"
  exit 1
rescue StandardError => e
  warn "\nERROR: #{e.class}: #{e.message}"
  exit 1
end
