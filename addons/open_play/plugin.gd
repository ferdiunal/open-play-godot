@tool
extends EditorPlugin
## Editor integration: registers the `OpenPlay` autoload when the addon is enabled.
##
## The addon works without this plugin; you can also add `open_play.gd` as an
## autoload named `OpenPlay` by hand (Project Settings > Globals).

const AUTOLOAD_NAME := "OpenPlay"
const AUTOLOAD_PATH := "res://addons/open_play/open_play.gd"

var _added := false


func _enter_tree() -> void:
	if not ProjectSettings.has_setting("autoload/" + AUTOLOAD_NAME):
		add_autoload_singleton(AUTOLOAD_NAME, AUTOLOAD_PATH)
		_added = true


func _exit_tree() -> void:
	if _added:
		remove_autoload_singleton(AUTOLOAD_NAME)
		_added = false
