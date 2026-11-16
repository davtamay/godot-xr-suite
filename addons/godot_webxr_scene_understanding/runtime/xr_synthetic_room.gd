extends Node3D
class_name XRSyntheticRoom

## Synthetic scene-understanding data for desktop and editor runs: generates
## a plausible scanned room (jittered surface chunks + semantic planes) and
## feeds it through the REAL mesh bridge's ingestion path, so managers,
## labels, the occlusion punch, collision, and signals all behave exactly as
## they do on a headset - without one. Pairs with the XR simulator the way
## synthetic environments pair with browser emulators.
##
## A room can also be AUTHORED: a JSON file naming the room's size, windows,
## doors, labelled planes and furniture volumes (see rooms/home_office.json
## and load_room). Same conventions as the rooms of IWER's SEM: metres, +Y up,
## the viewer starts at the origin facing -Z, walls are back (-Z), front (+Z),
## left (-X) and right (+X), and the labels are the WebXR ones a room scan
## reports. A test can then put the app in a known room and know what it holds.
##
## Inert on web exports by default (real platform data wins there); flip
## enable_on_web to debug the same pipeline in a flat browser tab.

@export var room_size := Vector3(4.0, 2.6, 3.5)
@export var include_furniture := true
## An authored room to load instead of the generated one: a path to a room
## JSON file, or the name of a built-in room (home_office).
@export var room_file := ""
## Vertex jitter (m) so surfaces read as scanned reconstruction, not CSG.
@export var scan_jitter := 0.008
## Chunks stream in over this window like a live scan; 0 = all at once.
@export var reveal_duration := 1.2
@export var visualize := true
@export var labels := true
@export var collision := true
@export var enable_on_web := false

const _BRIDGE_SCRIPT := "res://addons/godot_webxr_scene_understanding/runtime/webxr_mesh_bridge.gd"
const ROOMS_DIR := "res://addons/godot_webxr_scene_understanding/rooms"
## The semantic labels a room scan reports; anything else is refused.
const LABELS := ["desk", "couch", "floor", "ceiling", "wall", "door", "window", "table", "shelf",
		"bed", "screen", "lamp", "plant", "wall art", "other"]
## A Quest room scan covers at most 10 x 10 m and reports a few dozen objects.
const MAX_SIDE := 10.0
const MAX_ENTITIES := 40
const WALLS := ["back", "front", "left", "right"]

var _bridge: Node = null
# Queued [id, verts, indices, xform, label] entries, streamed by _process.
var _pending: Array = []
var _reveal_accum := 0.0
var _reveal_interval := 0.0
var _next_id := 1
var _built := false
## The authored room being shown, validated; empty for the generated room.
var _spec := {}
var room_name := ""
## Problems an authored room has that do not stop it loading.
var warnings: PackedStringArray = []


func _ready() -> void:
	set_process(false)
	if OS.has_feature("web") and not enable_on_web:
		return
	add_to_group("xr_synthetic_room")
	if not room_file.is_empty():
		var parsed: Variant = read_room(room_file)
		if parsed is String:
			push_error("XRSyntheticRoom: %s" % parsed)
		else:
			_spec = parsed
	# Bridges and managers build themselves in their own _ready; attach
	# after the tree settles so an existing bridge is found, not raced.
	_setup.call_deferred()


func _ensure_bridge() -> void:
	if _bridge != null:
		return
	_bridge = get_tree().get_first_node_in_group("webxr_mesh_bridge")
	if _bridge == null:
		# On native the bridge never joins its group (its _ready is
		# web-gated); adopt an inert instance if the scene carries one.
		_bridge = _find_by_method(get_tree().root, "synthetic_store_chunk")
	if _bridge == null:
		_bridge = (load(_BRIDGE_SCRIPT) as GDScript).new()
		_bridge.name = "SyntheticMeshBridge"
		add_child(_bridge)
	_bridge.auto_visualize = visualize
	_bridge.show_labels = labels
	_bridge.generate_collision = collision
	_bridge.enable_synthetic()


func _setup() -> void:
	if _built:
		# load_room got here first.
		return
	_ensure_bridge()
	_feed(reveal_duration)


func _feed(reveal: float) -> void:
	_bridge.synthetic_clear()
	_pending.clear()
	_next_id = 1
	_build_room()
	_built = true
	if reveal <= 0.0:
		while not _pending.is_empty():
			_feed_next()
		set_process(false)
	else:
		_reveal_accum = 0.0
		_reveal_interval = reveal / maxf(1.0, float(_pending.size()))
		set_process(true)


func _find_by_method(p_node: Node, p_method: String) -> Node:
	if p_node != self and p_node.has_method(p_method):
		return p_node
	for child in p_node.get_children():
		var hit := _find_by_method(child, p_method)
		if hit != null:
			return hit
	return null


func _process(delta: float) -> void:
	_reveal_accum += delta
	while not _pending.is_empty() and _reveal_accum >= _reveal_interval:
		_reveal_accum -= _reveal_interval
		_feed_next()
	if _pending.is_empty():
		set_process(false)


func _feed_next() -> void:
	var entry: Array = _pending.pop_front()
	_bridge.synthetic_store_chunk(entry[0], entry[1], entry[2], entry[3], entry[4])


func _build_room() -> void:
	var rng := RandomNumberGenerator.new()
	# Deterministic: a debug session reproduces the same "scan" every run.
	rng.seed = 0xB00C
	if not _spec.is_empty():
		_build_authored(rng)
		return
	room_name = "generated"
	var w := room_size.x
	var h := room_size.y
	var d := room_size.z
	_queue_shell(-w * 0.5, w * 0.5, -d * 0.5, d * 0.5, h, rng)
	if include_furniture:
		_queue_box(Vector3(-w * 0.22, 0.37, -d * 0.18), Vector3(0.55, 0.37, 0.33), "table", rng)
		_queue_box(Vector3(w * 0.28, 0.30, d * 0.22), Vector3(0.85, 0.30, 0.40), "couch", rng)


## Floor, ceiling and walls as scan chunks, with their planes. Semantic planes
## sit at surface centers: the label pass merges these with chunk labels,
## mirroring how Quest (planes) and Android XR (mesh labels) serve semantics
## through different modules.
func _queue_shell(x0: float, x1: float, z0: float, z1: float, h: float, rng: RandomNumberGenerator) -> void:
	var cx := (x0 + x1) * 0.5
	var cz := (z0 + z1) * 0.5
	var hw := (x1 - x0) * 0.5
	var hd := (z1 - z0) * 0.5
	_queue_grid(Vector3(cx, 0, cz), Vector3(hw, 0, 0), Vector3(0, 0, hd), "floor", rng)
	_queue_grid(Vector3(cx, h, cz), Vector3(hw, 0, 0), Vector3(0, 0, hd), "ceiling", rng)
	_queue_grid(Vector3(cx, h * 0.5, z0), Vector3(hw, 0, 0), Vector3(0, h * 0.5, 0), "wall", rng)
	_queue_grid(Vector3(cx, h * 0.5, z1), Vector3(hw, 0, 0), Vector3(0, h * 0.5, 0), "wall", rng)
	_queue_grid(Vector3(x0, h * 0.5, cz), Vector3(0, 0, hd), Vector3(0, h * 0.5, 0), "wall", rng)
	_queue_grid(Vector3(x1, h * 0.5, cz), Vector3(0, 0, hd), Vector3(0, h * 0.5, 0), "wall", rng)
	_bridge.synthetic_store_plane(1, Vector3(cx, 0, cz), "floor")
	_bridge.synthetic_store_plane(2, Vector3(cx, h, cz), "ceiling")
	_bridge.synthetic_store_plane(3, Vector3(cx, h * 0.5, z0), "wall")
	_bridge.synthetic_store_plane(4, Vector3(cx, h * 0.5, z1), "wall")
	_bridge.synthetic_store_plane(5, Vector3(x0, h * 0.5, cz), "wall")
	_bridge.synthetic_store_plane(6, Vector3(x1, h * 0.5, cz), "wall")


func _build_authored(rng: RandomNumberGenerator) -> void:
	room_name = str(_spec["name"])
	var b: Dictionary = _spec["bounds"]
	_queue_shell(b["x0"], b["x1"], b["z0"], b["z1"], b["height"], rng)
	var plane_id := 7
	for opening in _spec["openings"]:
		_bridge.synthetic_store_plane(plane_id, opening["position"], opening["label"])
		plane_id += 1
	for plane in _spec["planes"]:
		_bridge.synthetic_store_plane(plane_id, plane["position"], plane["label"])
		plane_id += 1
	for volume in _spec["volumes"]:
		_queue_box(volume["position"], (volume["size"] as Vector3) * 0.5, volume["label"], rng)


## A subdivided quad spanning +-p_u and +-p_v around p_center, jittered so
## it reads as reconstruction. Geometry is chunk-local on a translation-only
## pose, matching how devices serve chunks.
func _queue_grid(p_center: Vector3, p_u: Vector3, p_v: Vector3, p_label: String, p_rng: RandomNumberGenerator, p_subdiv := 6) -> void:
	var verts := PackedVector3Array()
	var normal := p_u.cross(p_v)
	if normal.length_squared() > 0.0:
		normal = normal.normalized()
	for row in p_subdiv + 1:
		for col in p_subdiv + 1:
			var su := (float(col) / p_subdiv) * 2.0 - 1.0
			var sv := (float(row) / p_subdiv) * 2.0 - 1.0
			var jitter := normal * p_rng.randf_range(-scan_jitter, scan_jitter)
			verts.push_back(p_u * su + p_v * sv + jitter)
	var indices := PackedInt32Array()
	var stride := p_subdiv + 1
	for row in p_subdiv:
		for col in p_subdiv:
			var a := row * stride + col
			indices.append_array(PackedInt32Array([a, a + 1, a + stride, a + 1, a + stride + 1, a + stride]))
	_pending.push_back([_next_id, verts, indices, Transform3D(Basis(), p_center), p_label])
	_next_id += 1


func _queue_box(p_center: Vector3, p_half: Vector3, p_label: String, p_rng: RandomNumberGenerator) -> void:
	var verts := PackedVector3Array()
	for corner in 8:
		var sign := Vector3(
			-1.0 if (corner & 1) == 0 else 1.0,
			-1.0 if (corner & 2) == 0 else 1.0,
			-1.0 if (corner & 4) == 0 else 1.0)
		var jitter := Vector3(
			p_rng.randf_range(-scan_jitter, scan_jitter),
			p_rng.randf_range(-scan_jitter, scan_jitter),
			p_rng.randf_range(-scan_jitter, scan_jitter))
		verts.push_back(sign * p_half + jitter)
	var indices := PackedInt32Array([
		0, 1, 3, 0, 3, 2, # -y? faces cover the box; the scan material is cull-disabled.
		4, 6, 7, 4, 7, 5,
		0, 2, 6, 0, 6, 4,
		1, 5, 7, 1, 7, 3,
		0, 4, 5, 0, 5, 1,
		2, 3, 7, 2, 7, 6,
	])
	_pending.push_back([_next_id, verts, indices, Transform3D(Basis(), p_center), p_label])
	_next_id += 1


## Drops and re-feeds the room (e.g. after changing exports at runtime).
func rebuild() -> void:
	if _bridge == null:
		return
	_feed(0.0)


# -----------------------------------------------------------------------------
# Authored rooms
# -----------------------------------------------------------------------------

## The file a built-in room name or a path refers to.
static func room_path(room: String) -> String:
	if room.ends_with(".json"):
		return room
	return "%s/%s.json" % [ROOMS_DIR, room]


## The built-in rooms, by name.
static func built_in_rooms() -> PackedStringArray:
	var out := PackedStringArray()
	for file in DirAccess.get_files_at(ROOMS_DIR):
		if file.ends_with(".json"):
			out.append(file.get_basename())
	return out


## A room, read and validated: from a built-in name, a path, or a dictionary
## in the file's own shape. Returns the room ready to build, or what is wrong.
static func read_room(room: Variant) -> Variant:
	var raw: Variant = room
	if room is String:
		var path := room_path(room)
		if not FileAccess.file_exists(path):
			return "no room %s (built in: %s)" % [room, ", ".join(built_in_rooms())]
		raw = JSON.parse_string(FileAccess.get_file_as_string(path))
		if not (raw is Dictionary):
			return "%s is not a room: not a JSON object" % path
	if not (raw is Dictionary):
		return "a room is a name, a path, or a dictionary"
	return validate_room(raw)


static func _vec3(value: Variant) -> Variant:
	if value is Array and (value as Array).size() == 3:
		return Vector3(float(value[0]), float(value[1]), float(value[2]))
	return null


## Checks a room against the same realism rules IWER's rooms keep: at most
## 10 x 10 m, windows and doors that fit their wall and do not overlap, known
## labels, furniture inside the room and not inside other furniture.
static func validate_room(raw: Dictionary) -> Variant:
	var allowed := ["name", "source", "width", "depth", "height", "z0", "windows", "doors", "planes", "volumes"]
	for key in raw:
		if not (key in allowed):
			return "a room has no '%s'. Allowed: %s" % [key, ", ".join(allowed)]
	var width := float(raw.get("width", 0.0))
	var depth := float(raw.get("depth", 0.0))
	var height := float(raw.get("height", 2.7))
	if width <= 0.0 or depth <= 0.0 or width > MAX_SIDE or depth > MAX_SIDE:
		return "width and depth must be over 0 and at most %d m (a room scan's reach)" % MAX_SIDE
	if height < 2.0 or height > 5.0:
		return "height must be 2 to 5 m"
	var z0 := float(raw.get("z0", -depth * 0.5))
	var bounds := {"x0": -width * 0.5, "x1": width * 0.5, "z0": z0, "z1": z0 + depth, "height": height}
	if not (0.0 > bounds["z0"] and 0.0 < bounds["z1"]):
		return "the viewer starts at the origin, so the room must contain it (z0 below 0, z0 + depth above it)"
	var spec := {"name": str(raw.get("name", "room")), "bounds": bounds, "openings": [], "planes": [], "volumes": [],
			"warnings": []}
	var spans := {}
	for kind in ["windows", "doors"]:
		for i in (raw.get(kind, []) as Array).size():
			var o: Dictionary = raw[kind][i]
			var what := "%s[%d]" % [kind, i]
			var wall := str(o.get("wall", ""))
			if not (wall in WALLS):
				return "%s: wall must be one of %s" % [what, ", ".join(WALLS)]
			var along_x := wall == "back" or wall == "front"
			var half_wall := width * 0.5 if along_x else depth * 0.5
			var mid := 0.0 if along_x else z0 + depth * 0.5
			var at := float(o.get("at", mid))
			var ow := float(o.get("width", 0.9 if kind == "doors" else 1.2))
			var bottom := 0.0 if kind == "doors" else float(o.get("sill", 0.9))
			var top := float(o.get("height", 2.06)) if kind == "doors" else float(o.get("head", 2.2))
			if absf(at - mid) + ow * 0.5 > half_wall + 0.001:
				return "%s does not fit the %s wall" % [what, wall]
			if top > height or bottom >= top:
				return "%s: its top must be above its bottom and below the ceiling" % what
			for other in spans.get(wall, []):
				if absf(at - float(other[0])) < (ow + float(other[1])) * 0.5:
					return "%s overlaps another opening on the %s wall" % [what, wall]
			spans[wall] = spans.get(wall, []) + [[at, ow]]
			var y := (bottom + top) * 0.5
			var position := Vector3(at, y, z0) if wall == "back" else Vector3(at, y, z0 + depth) if wall == "front" \
					else Vector3(-width * 0.5, y, at) if wall == "left" else Vector3(width * 0.5, y, at)
			spec["openings"].append({"label": "window" if kind == "windows" else "door", "position": position})
	for kind in ["planes", "volumes"]:
		for i in (raw.get(kind, []) as Array).size():
			var e: Dictionary = raw[kind][i]
			var what := "%s[%d]%s" % [kind, i, (" (%s)" % e["label"]) if e.has("label") else ""]
			var label := str(e.get("label", ""))
			if not (label in LABELS):
				return "%s: '%s' is not a room-scan label. One of %s" % [what, label, ", ".join(LABELS)]
			var position: Variant = _vec3(e.get("position"))
			if position == null:
				return "%s: position must be [x, y, z]" % what
			var p: Vector3 = position
			if p.x < bounds["x0"] - 0.05 or p.x > bounds["x1"] + 0.05 or p.z < z0 - 0.05 or p.z > z0 + depth + 0.05 \
					or p.y < -0.05 or p.y > height + 0.05:
				return "%s is outside the room" % what
			if kind == "planes":
				spec["planes"].append({"label": label, "position": p})
				continue
			var size: Variant = _vec3(e.get("size"))
			if size == null or (size as Vector3).x <= 0.0 or (size as Vector3).y <= 0.0 or (size as Vector3).z <= 0.0:
				return "%s: size must be [w, h, d], each above 0" % what
			var half: Vector3 = (size as Vector3) * 0.5
			var lo: Vector3 = p - half
			var hi: Vector3 = p + half
			if lo.x < bounds["x0"] - 0.01 or hi.x > bounds["x1"] + 0.01 or lo.z < z0 - 0.01 or hi.z > z0 + depth + 0.01 \
					or lo.y < -0.01 or hi.y > height + 0.01:
				return "%s does not fit inside the room" % what
			for other in spec["volumes"]:
				var olo: Vector3 = (other["position"] as Vector3) - (other["size"] as Vector3) * 0.5
				var ohi: Vector3 = (other["position"] as Vector3) + (other["size"] as Vector3) * 0.5
				var overlap := lo.x < ohi.x - 0.005 and hi.x > olo.x + 0.005 and lo.y < ohi.y - 0.005 \
						and hi.y > olo.y + 0.005 and lo.z < ohi.z - 0.005 and hi.z > olo.z + 0.005
				# A chair or stool ("other") may tuck under a table or desk.
				var tucked := "other" in [label, other["label"]] and (["desk", "table"].has(label) or ["desk", "table"].has(other["label"]))
				if overlap and not tucked:
					return "%s overlaps the %s at %s" % [what, other["label"], other["position"]]
			spec["volumes"].append({"label": label, "position": p, "size": size})
	var entities: int = 6 + spec["openings"].size() + spec["planes"].size() + spec["volumes"].size()
	if entities > MAX_ENTITIES:
		spec["warnings"].append("%d detected entities; a room scan reports at most about %d" % [entities, MAX_ENTITIES])
	return spec


## Loads an authored room (a built-in name, a path, or a dictionary) in place
## of whatever is showing, through the bridge. Returns "" or what is wrong.
## `reveal` streams the chunks in over that many seconds; 0 loads at once.
func load_room(room: Variant, reveal := 0.0) -> String:
	if OS.has_feature("web") and not enable_on_web:
		return "authored rooms feed the desktop pipeline; a headset serves its real room"
	var parsed: Variant = read_room(room)
	if parsed is String:
		return parsed
	_spec = parsed
	warnings = PackedStringArray(_spec["warnings"])
	_ensure_bridge()
	_feed(reveal)
	return ""


## What the bridge now holds - counted from the bridge, not from the spec, so
## it says what the app was actually given.
func summary() -> Dictionary:
	var by_label := {}
	if _bridge != null:
		for id in _bridge._chunks:
			var label := str(_bridge._chunks[id]["label"])
			by_label[label] = int(by_label.get(label, 0)) + 1
		for id in _bridge._planes:
			var label := "%s (plane)" % str(_bridge._planes[id]["label"])
			by_label[label] = int(by_label.get(label, 0)) + 1
	return {
		"room": room_name,
		"surfaces": _bridge.get_surface_count() if _bridge != null else 0,
		"planes": (_bridge._planes as Dictionary).size() if _bridge != null else 0,
		"pending": _pending.size(),
		"labels": by_label,
		"warnings": Array(warnings),
	}


## What is straight below `from`: the height hit and the room label of the
## surface, or the name of a scene body that is not part of the room. Needs a
## physics step after a load before the room's bodies can be hit.
func probe_down(from: Vector3, reach := 5.0) -> Dictionary:
	var query := PhysicsRayQueryParameters3D.create(from, from + Vector3.DOWN * reach)
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	if hit.is_empty():
		return {"from": from, "hit": false}
	var label := "scene: %s" % str((hit["collider"] as Node).name)
	if _bridge != null:
		for id in _bridge._bodies:
			if _bridge._bodies[id] == hit["collider"]:
				label = str(_bridge._chunks[id]["label"])
				break
	return {"from": from, "hit": true, "y": snappedf((hit["position"] as Vector3).y, 0.001), "label": label}
