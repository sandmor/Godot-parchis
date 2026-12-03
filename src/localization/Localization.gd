extends Node
## English is the source language. Only an explicit preference changes the UI locale.
const DEFAULT_LANGUAGE := "en"
const LANGUAGES := ["en", "es"]
const CSV_PATH := "res://src/localization/translations.csv"
var settings_path := "user://language.cfg"
var _csv_loaded := false

func _enter_tree() -> void:
	_load_csv_overlay()
	restore()

func _load_csv_overlay() -> void:
	if _csv_loaded or not FileAccess.file_exists(CSV_PATH):
		return
	var file := FileAccess.open(CSV_PATH, FileAccess.READ)
	if file == null:
		return
	var header: PackedStringArray = file.get_csv_line()
	if header.size() < 3:
		return
	var en_tr := Translation.new()
	en_tr.locale = "en"
	var es_tr := Translation.new()
	es_tr.locale = "es"
	while not file.eof_reached():
		var row: PackedStringArray = file.get_csv_line()
		if row.size() < 3:
			continue
		var key: String = row[0].strip_edges()
		if key.is_empty():
			continue
		en_tr.add_message(key, row[1])
		es_tr.add_message(key, row[2])
	TranslationServer.add_translation(en_tr)
	TranslationServer.add_translation(es_tr)
	_csv_loaded = true

func restore() -> void:
	var config := ConfigFile.new()
	var language := DEFAULT_LANGUAGE
	if config.load(settings_path) == OK:
		language = str(config.get_value("localization", "language", DEFAULT_LANGUAGE))
	set_language(language, false)

func set_language(language: String, persist: bool = true) -> void:
	var selected := language if language in LANGUAGES else DEFAULT_LANGUAGE
	TranslationServer.set_locale(selected)
	if persist:
		var config := ConfigFile.new()
		config.set_value("localization", "language", selected)
		var error := config.save(settings_path)
		if error != OK:
			push_warning("Could not save language preference: %s" % error_string(error))
