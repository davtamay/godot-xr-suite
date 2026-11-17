@tool
extends EditorPlugin

## All runtime classes are plain class_name scripts, so the toolkit works even
## when this plugin is disabled. Enabling it adds the "XR Suite" dock: project
## preset-driven Project Validator/addon resolution plus the Scene Blocks catalog.

const _DOCK := preload("res://addons/godot_xr_interaction_toolkit/editor/xr_blocks_dock.gd")
const _EXPORT_CLEANUP := preload(
	"res://addons/godot_xr_interaction_toolkit/editor/xr_export_cleanup_plugin.gd"
)
const _SETUP := preload("res://addons/godot_xr_interaction_toolkit/editor/xr_project_setup.gd")
const _STARTER_SCENE := "res://xr_main.tscn"

var _dock: Control
var _export_cleanup: EditorExportPlugin
var _first_run: ConfirmationDialog


func _enter_tree() -> void:
	_export_cleanup = _EXPORT_CLEANUP.new()
	add_export_plugin(_export_cleanup)
	_dock = _DOCK.new()
	add_control_to_dock(DOCK_SLOT_RIGHT_UL, _dock)


func _exit_tree() -> void:
	if _export_cleanup:
		remove_export_plugin(_export_cleanup)
		_export_cleanup = null
	if _dock:
		remove_control_from_docks(_dock)
		_dock.queue_free()
		_dock = null


## Runs when someone enables the plugin (not on every editor start): if the
## project is not set up for XR yet, offers to do it in one step, so copying
## the addons in and enabling the plugin is the whole installation.
func _enable_plugin() -> void:
	_offer_first_run_setup.call_deferred()


func _offer_first_run_setup() -> void:
	var missing := PackedStringArray()
	for row in _SETUP.run_project_checks():
		if not row.get("ok", true):
			missing.append("- " + str(row.get("label", row.get("id", ""))))
	var needs_scene := str(ProjectSettings.get_setting("application/run/main_scene", "")).is_empty()
	if needs_scene:
		missing.append("- Create %s (rig, hands, floor, a grabbable cube) as the main scene" % _STARTER_SCENE)
	if missing.is_empty():
		return
	_first_run = ConfirmationDialog.new()
	_first_run.title = "Set Up This Project for XR"
	_first_run.dialog_text = "XR Suite can set this project up now:

%s

You can do it later from the XR Suite dock." % "
".join(missing)
	_first_run.ok_button_text = "Set Up"
	_first_run.cancel_button_text = "Not Now"
	_first_run.confirmed.connect(_run_first_run_setup.bind(needs_scene))
	_first_run.canceled.connect(_first_run.queue_free)
	EditorInterface.get_base_control().add_child(_first_run)
	_first_run.popup_centered()


func _run_first_run_setup(create_scene: bool) -> void:
	for line in _SETUP.setup_project():
		print("XR Suite setup: ", line)
	if create_scene and not FileAccess.file_exists(_STARTER_SCENE):
		var error := _SETUP.save_starter_scene(_STARTER_SCENE)
		if error.is_empty():
			ProjectSettings.set_setting("application/run/main_scene", _STARTER_SCENE)
			ProjectSettings.save()
			EditorInterface.get_resource_filesystem().scan()
			EditorInterface.open_scene_from_path(_STARTER_SCENE)
		else:
			push_error("XR Suite setup: " + error)
	if _dock and _dock.has_method("refresh"):
		_dock.refresh()
	_first_run.queue_free()
