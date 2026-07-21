# `detect_kanji.rb`

A utility script that cross-references vocabulary and sentence cards in my target Anki deck against dedicated Kanji cards to identify missing kanji I need to learn or migrate.

---

## What It Does

1. **Scans Target Cards:** Reads all cards in my specified target deck (`Japanese 2026`) matching target note types (Word and Sentence cards).
2. **Extracts Kanji:** Pulls out every unique kanji character using Unicode property matching (`\p{Han}`).
3. **Cross-References Anki:** Checks if a corresponding `Japanese Kanji Note` already exists:
* **In Target Deck:** Ignored (already covered).
* **In an Old/Legacy Deck:** Flagged, showing which deck currently holds it.
* **Not in Anki:** Flagged as missing completely.


4. **Applies Skip List:** Ignores any kanji listed in `kanji_skip_list.yml` (e.g., numbers, simple primitives, or ones I already know).
5. **Interactive Review:** Prompts for flagged kanji and allows me to append new ones to `kanji_skip_list.yml` on the fly.

---

## Prerequisites

* **Ruby:** Standard installation with `net/http`, `json`, `yaml`, and `set` (all built-in standard libraries).
* **Anki:** Anki must be running with the **AnkiConnect** add-on installed (default port `8765`).

---

## Usage

1. Open Anki.
2. Run the script from the terminal:

```bash
ruby detect_kanji.rb

```

---

## Configuration

If the deck names or note structures change in the future, edit these constants at the top of `detect_kanji.rb`:

```ruby
TARGET_DECK       = "Japanese 2026"
TARGET_CARD_TYPES = ["Japanese 2022 Word Card", "Japanese 2022 Sentence Card"]
TARGET_CARD_FIELD = "Kanji Diagram Source"

KANJI_CARD_TYPE   = "Japanese Kanji Note"
KANJI_CARD_FIELD  = "Kanji Diagram Source"
YAML_FILE_PATH    = "kanji_skip_list.yml"

```

---

## Generated Files

* `kanji_skip_list.yml`: Created automatically on the first skip. Contains a sorted YAML array of kanji characters to ignore in future runs.
