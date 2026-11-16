extends RefCounted

## One hand's steps - reaches, presses, pinches, holds and microgestures -
## planned into motion a person would make and played on the scene's clock.
## Driven by XRRemoteActuator's `sequence` action; see its documentation there.
##
## A port of the step model in IWER's run_sequence (packages/iwer/src/remote/
## sequence.ts, github.com/meta-quest/immersive-web-emulation-runtime at
## f05f2e4140c6, MIT, Copyright (c) Meta Platforms, Inc. and affiliates): the
## arc path, the reach and press timing, the pre-shaped pinch closing at
## arrival, the implied anchors, the head that turns toward the target, and a
## segment's end state shown for one frame before the next starts. Two parts
## are different here, on purpose: targets are named interactables answering
## drive_hint(), so a step says what to touch rather than where it is; and
## there is no body to walk or lean, because this rig has none. IWER's
## obstacle arcs and resting other hand are not ported.
##
## The MIT notice for the ported parts:
##
## Permission is hereby granted, free of charge, to any person obtaining a copy
## of this software and associated documentation files (the "Software"), to deal
## in the Software without restriction, including without limitation the rights
## to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
## copies of the Software, and to permit persons to whom the Software is
## furnished to do so, subject to the following conditions:
##
## The above copyright notice and this permission notice shall be included in all
## copies or substantial portions of the Software.
##
## THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
## IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
## FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
## AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
## LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
## OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
## SOFTWARE.

const STEP_KEYS := [
	"label", "duration", "position", "normal", "target", "at", "offset", "approach", "depart",
	"press", "anchor", "orientation", "pose", "fingers", "pinch", "microgesture",
]
const SEQUENCE_KEYS := ["type", "hand", "steps", "gaze", "dry_run"]
## Keys IWER takes that have nothing to act on here, with what to do instead.
const NOT_HERE := {
	"body": "this rig has no body to walk or lean; place the viewpoint with a `view` action",
	"idleHand": "the other hand stays where the drive left it; pose it before the sequence",
	"poseId": "this is `pose` here",
	"orient": "this is `orientation` in a step",
	"dryRun": "this is `dry_run` here",
	"device": "this is `hand` here (0 left, 1 right)",
}

const PINCH_CLOSE_S := 0.28
const PINCH_HOLD_S := 0.06
## Pinch that opens the thumb and index to about a 5 cm grip aperture.
const PRESHAPE_PINCH := 0.5
## A pinch reads as closed from here, and lets go of what it holds below RELEASE.
const CLOSED_PINCH := 0.9
const RELEASE_PINCH := 0.7
## Share of a gaze shift the head makes; the eyes do the rest.
const GAZE_HEAD_SHARE := 0.7
const HEAD_LEAD_S := 0.22
const PRESS_DEFAULTS := {"depth": 0.0, "hold": 0.03, "retract": 0.06}
const RETRACT_S := 0.25
const MICRO_READY_S := 0.3
## Longest step of sequence time one frame may take: a hitch moves the hand
## further along its path, never past a segment it skipped.
const MAX_FRAME_S := 0.1
## t^REACH_SKEW maps 0.4 to 0.5, which moves a reach's speed peak earlier.
const REACH_SKEW := 0.7564707973660301
## Free fingers fold in for a precision pinch, more toward the little finger.
const PINCH_CURL := {"middle": 0.35, "ring": 0.45, "pinky": 0.55}

var host: Node
var hand := 1
var gaze := "fixed"
var segments: Array = []
var error := ""

var _index := -1
var _seg_time := 0.0
var _carry := 0.0
var _stall := false
var _ending := false
var finished := false
var _clock := 0.0
## What a segment continues from: anchor, base joints (the pose with no pinch),
## pinch, wrist rotation and wrist position. Real for a run, simulated for a plan.
var _state := {}
var _auto_depart := {}
var _pinch_joints: Array = []


## A cubic Bezier from `start` to `end` that leaves along a start tangent and
## arrives along an end tangent, sampled by arc length, so one easing over its
## length lifts, travels and comes in as a single motion.
class ArcPath:
	var samples := PackedVector3Array()
	var lengths := PackedFloat32Array()
	var length := 0.0

	func _init(start: Vector3, end: Vector3, start_tangent := {}, end_tangent := {}) -> void:
		var chord := start.distance_to(end)
		var handle := func(t: Dictionary) -> float:
			if t.is_empty():
				return 0.0
			var d := float(t["distance"])
			return minf(maxf(d * 1.25, chord * 0.25), chord * 0.6 + d)
		var p1 := start.lerp(end, 1.0 / 3.0)
		if not start_tangent.is_empty():
			p1 = start + (start_tangent["direction"] as Vector3) * float(handle.call(start_tangent))
		var p2 := start.lerp(end, 2.0 / 3.0)
		if not end_tangent.is_empty():
			p2 = end + (end_tangent["direction"] as Vector3) * float(handle.call(end_tangent))
		var n := 1 if chord < 0.00001 and start_tangent.is_empty() and end_tangent.is_empty() else 96
		var total := 0.0
		for i in n + 1:
			var t := float(i) / float(n)
			var u := 1.0 - t
			var p := start * (u * u * u) + p1 * (3.0 * u * u * t) + p2 * (3.0 * u * t * t) + end * (t * t * t)
			if i > 0:
				total += samples[i - 1].distance_to(p)
			samples.append(p)
			lengths.append(total)
		length = total

	func at(s: float) -> Vector3:
		if length <= 0.0:
			return samples[0]
		var d := clampf(s, 0.0, 1.0) * length
		var lo := 0
		var hi := lengths.size() - 1
		while hi - lo > 1:
			var mid := (lo + hi) >> 1
			if lengths[mid] <= d:
				lo = mid
			else:
				hi = mid
		var span := lengths[hi] - lengths[lo]
		return samples[lo].lerp(samples[hi], (d - lengths[lo]) / span if span > 0.0 else 0.0)


static func ease_by(easing: String, t: float) -> float:
	var c := clampf(t, 0.0, 1.0)
	if easing == "reach":
		c = pow(c, REACH_SKEW)
	if easing == "linear":
		return c
	return clampf(c * c * c * (10.0 + c * (-15.0 + 6.0 * c)), 0.0, 1.0)


## Seconds for a reach: slow enough that the hand peaks below about 0.9 m/s,
## plus time for a large wrist turn or a change of pose.
static func auto_move_seconds(path_length: float, turn_deg: float, pose_change: bool) -> float:
	return minf(1.8, maxf(maxf(0.45 + 1.1 * path_length, 2.1 * path_length),
			maxf(0.3 + turn_deg / 220.0 if turn_deg > 1.0 else 0.0, 0.4 if pose_change else 0.0)))


static func _angle_deg(a: Basis, b: Basis) -> float:
	return rad_to_deg(a.get_rotation_quaternion().angle_to(b.get_rotation_quaternion()))


static func _pinch_value(pinch: Variant) -> float:
	if pinch is Dictionary:
		return float((pinch as Dictionary).get("value", 0.0))
	return float(pinch)


static func _places(step: Dictionary) -> bool:
	return step.has("position") or step.has("target") or step.has("offset")


func _init(actuator: Node, action: Dictionary) -> void:
	host = actuator
	hand = int(action.get("hand", 1))
	gaze = str(action.get("gaze", "fixed"))
	error = _plan(action)
	if error.is_empty() and gaze == "follow" and not bool(action.get("dry_run", false)):
		host._own_view()


func _where(index: int, step: Dictionary) -> String:
	return "step %d%s" % [index, (" (%s)" % step["label"]) if step.has("label") else ""]


## Validates the steps and expands them into segments. Geometry that depends on
## where things are when a segment starts is worked out then, by _prepare.
func _plan(action: Dictionary) -> String:
	for key in action:
		if NOT_HERE.has(key):
			return "sequence: '%s' - %s" % [key, NOT_HERE[key]]
		if not (key in SEQUENCE_KEYS):
			return "sequence: unknown key '%s'. Allowed: %s" % [key, ", ".join(SEQUENCE_KEYS)]
	if not XRHandIdentity.is_valid(hand):
		return "sequence drives one hand: hand must be 0 (left) or 1 (right)"
	if not (gaze in ["fixed", "follow"]):
		return "sequence: gaze must be 'fixed' or 'follow'"
	var steps: Variant = action.get("steps", [])
	if not (steps is Array) or (steps as Array).is_empty():
		return "sequence needs a non-empty steps array"
	var anchor_seen := false
	for index in (steps as Array).size():
		var original: Variant = steps[index]
		if not (original is Dictionary):
			return "step %d must be an object" % index
		var step: Dictionary = (original as Dictionary).duplicate(true)
		var at := _where(index, step)
		for key in step:
			if NOT_HERE.has(key):
				return "%s: '%s' - %s" % [at, key, NOT_HERE[key]]
			if not (key in STEP_KEYS):
				return "%s: unknown key '%s'. Allowed: %s" % [at, key, ", ".join(STEP_KEYS)]
		if step.has("position") and step.has("target"):
			return "%s: give a position or a target, not both" % at
		if step.has("position") and not (step["position"] is Array and (step["position"] as Array).size() == 3):
			return "%s: position must be [x, y, z]" % at
		if step.has("duration") and not (str(step["duration"]) == "auto" or typeof(step["duration"]) in [TYPE_INT, TYPE_FLOAT]):
			return "%s: duration must be seconds or \"auto\"" % at
		if step.has("pinch"):
			var p := _pinch_value(step["pinch"])
			if p < 0.0 or p > 1.0:
				return "%s: pinch must be between 0 and 1" % at
		# Implied defaults: a press is made with the index fingertip of a pointing
		# hand; a pinch that closes on a placement is made at the grasp point.
		if step.has("press"):
			if step.has("anchor") and str(step["anchor"]) != "index-tip":
				return "%s: press is made with anchor 'index-tip'" % at
			if not _places(step):
				return "%s: press needs a target or a position with a normal" % at
			if step.has("position") and not step.has("normal"):
				return "%s: press at a position needs its surface normal" % at
			step["anchor"] = "index-tip"
			if not step.has("pose"):
				step["pose"] = {"value": "point", "start": 0.0, "end": 0.5}
				if not step.has("fingers"):
					step["fingers"] = {"thumb": {"to": "fist", "weight": 0.6}}
		elif step.has("pinch") and _pinch_value(step["pinch"]) >= CLOSED_PINCH and not step.has("anchor") and _places(step):
			step["anchor"] = "grasp"
		if step.has("anchor"):
			anchor_seen = true
		if _places(step) and not anchor_seen:
			return ("%s places the hand but no anchor has been named yet. Add \"anchor\" (\"index-tip\" "
					+ "to touch, \"grasp\" to pinch, \"wrist\" to place the hand)") % at
		var label := str(step.get("label", "step %d" % index))
		var next_places := index + 1 < (steps as Array).size() and steps[index + 1] is Dictionary \
				and _places(steps[index + 1])
		if step.has("microgesture"):
			segments.append({"step": index, "label": label, "kind": "microgesture", "spec": step, "stall_after": true})
		elif step.has("press"):
			var press: Dictionary = PRESS_DEFAULTS.duplicate()
			if step["press"] is Dictionary:
				for key in step["press"]:
					if not PRESS_DEFAULTS.has(key):
						return "%s: press has no '%s'. Allowed: depth, hold, retract" % [at, key]
					press[key] = float(step["press"][key])
			step["press"] = press
			segments.append({"step": index, "label": label, "kind": "press", "spec": step, "stall_after": false})
			segments.append({"step": index, "label": label, "kind": "press-hold", "spec": step, "stall_after": not next_places,
					"next_places": next_places})
			if not next_places:
				segments.append({"step": index, "label": label, "kind": "retract", "spec": step, "stall_after": true})
		else:
			segments.append({"step": index, "label": label, "kind": "move" if _places(step) else "hold",
					"spec": step, "stall_after": true, "next_places": next_places})
	return ""


# -----------------------------------------------------------------------------
# State: where the hand is, as joints and a wrist
# -----------------------------------------------------------------------------

func _align() -> Basis:
	return host._bind[hand]["align"]


## The live hand, read when a segment starts.
func _read_live(show := true) -> Dictionary:
	var joints: Array = []
	if host._hand_state.has(hand):
		joints = host._hand_state[hand]["joints"]
	else:
		# A hand nobody has posed yet starts relaxed where its tracker is.
		joints = host._named_pose(hand, "relaxed")
		if show:
			host._show_pose(hand, joints, "relaxed", {})
	var prior: Dictionary = host._sequence_hands.get(hand, {})
	# The base is the pose with no pinch in it. A hand last shaped by something
	# other than a sequence is its own base, unpinched.
	var base: Array = prior["base"] if prior.get("joints") == joints else joints
	return {
		"anchor": str(_state.get("anchor", prior.get("anchor", "wrist"))),
		"base": base,
		"pose": str(host._hand_state[hand]["pose"]) if host._hand_state.has(hand) else "relaxed",
		"pinch": float(prior.get("pinch", 0.0)) if prior.get("joints") == joints else 0.0,
		"basis": host._hand_world_basis(hand),
		"wrist": host._last_pos[clampi(hand, 0, 1)],
		"grasp": prior.get("grasp", Vector3.INF),
		"look": _camera_look(),
	}


func _camera_look() -> Dictionary:
	var camera: Camera3D = host.get_viewport().get_camera_3d() if host.get_viewport() != null else null
	if camera == null:
		return {}
	return {"eye": camera.global_position, "at": camera.global_position - camera.global_basis.z}


## The hand's joints with a pinch of `p` applied: the thumb and index blended
## toward the pinch pose, the rest of the hand keeping its shape - what IWER
## does with its captured pinch skeleton. The pinch pose is the fitted library
## one with its thumb solved onto the index, so a full pinch lands the gap the
## select threshold expects on this hand model. Swinging the thumb alone does
## not get there: from a relaxed hand it stopped 51 mm short.
func _pinched(base: Array, p: float) -> Array:
	if p <= 0.0:
		return base
	if _pinch_joints.is_empty():
		_pinch_joints = host._named_pose(hand, "pinch")
	return host._pose_math.blend_pose(base, {
		"thumb": {"joints": _pinch_joints, "weight": p},
		"index": {"joints": _pinch_joints, "weight": p},
	})


## Where the thumb and index meet in a full pinch of this hand shape: the grasp
## point, which stays put while the hand closes around it.
func _grasp_local(base: Array) -> Vector3:
	var closed := _pinched(base, 1.0)
	return ((closed[XRHandTracker.HAND_JOINT_INDEX_FINGER_TIP] as Transform3D).origin
			+ (closed[XRHandTracker.HAND_JOINT_THUMB_TIP] as Transform3D).origin) * 0.5


func _anchor_local(anchor: String, joints: Array, grasp: Vector3) -> Vector3:
	if anchor == "grasp":
		return grasp
	match anchor:
		"index-tip":
			return (joints[XRHandTracker.HAND_JOINT_INDEX_FINGER_TIP] as Transform3D).origin
		"thumb-tip":
			return (joints[XRHandTracker.HAND_JOINT_THUMB_TIP] as Transform3D).origin
		"palm":
			return (joints[XRHandTracker.HAND_JOINT_PALM] as Transform3D).origin
	var by_name: Dictionary = host._pose_math.joint_name_map()
	if by_name.has(anchor):
		return (joints[by_name[anchor]] as Transform3D).origin
	return Vector3.INF


func _anchor_world(state: Dictionary, anchor: String) -> Vector3:
	var joints := _pinched(state["base"], float(state["pinch"]))
	var grasp: Vector3 = state["grasp"] if (state["grasp"] as Vector3).is_finite() else _grasp_local(state["base"])
	return (state["wrist"] as Vector3) + ((state["basis"] as Basis) * _align()) * _anchor_local(anchor, joints, grasp)


# -----------------------------------------------------------------------------
# Placement: where a step sends its anchor
# -----------------------------------------------------------------------------

## {point, normal, release, name} for a step, or an error string. A target's
## point comes from its drive_hint(); its normal from the hint's own `normal`,
## or from the line between its approach point and its point.
func _placement(step: Dictionary, state: Dictionary) -> Variant:
	var offset: Vector3 = host._vec(step["offset"]) if step.has("offset") else Vector3.ZERO
	if step.has("position"):
		var normal: Vector3 = Vector3.INF
		if step.has("normal"):
			normal = host._direction(step["normal"], host._vec(step["position"]))
		return {"point": host._vec(step["position"]) + offset, "normal": normal, "release": Vector3.INF, "name": ""}
	if not step.has("target"):
		# An offset alone moves from where the anchor is now.
		return {"point": _anchor_world(state, str(state["anchor"])) + offset, "normal": Vector3.INF,
				"release": Vector3.INF, "name": ""}
	var target_name := str(step["target"])
	var subject: Node = host._hint_node(target_name)
	if subject == null:
		return "no target %s" % target_name
	var hint: Dictionary = subject.call("drive_hint")
	if hint.is_empty():
		return "target %s asks not to be driven: its drive_hint() is empty" % target_name
	var at := str(step.get("at", "point"))
	if typeof(hint.get(at)) != TYPE_VECTOR3:
		return "target %s has no %s point" % [target_name, at]
	var point: Vector3 = hint[at]
	var normal_dir: Vector3 = Vector3.INF
	if typeof(hint.get("normal")) == TYPE_VECTOR3:
		normal_dir = (hint["normal"] as Vector3).normalized()
	elif at == "point" and typeof(hint.get("approach")) == TYPE_VECTOR3 \
			and (hint["approach"] as Vector3).distance_to(point) > 0.001:
		normal_dir = ((hint["approach"] as Vector3) - point).normalized()
	host._send_reading("target %s.%s=[%.3f, %.3f, %.3f]" % [target_name, at, point.x, point.y, point.z],
			String(host._scene_root().get_path_to(subject)))
	return {
		"point": point + offset,
		"normal": normal_dir,
		"approach": hint.get("approach", Vector3.INF),
		"release": hint.get("release", Vector3.INF),
		"name": target_name,
	}


## The pressing hand: fingers along the forearm, tipped 0.45 into the surface,
## palm facing it - the way a finger meets a button.
func _press_basis(point: Vector3, normal: Vector3) -> Basis:
	var head: Dictionary = host._head_frame()
	var right: Vector3 = head["right"]
	var forward: Vector3 = head["forward"]
	var outward := 0.18 if hand == XRInputAdapter.Hand.RIGHT else -0.18
	var shoulder: Vector3 = (head["eye"] as Vector3) + right * outward + Vector3.DOWN * 0.25 - forward * 0.05
	var elbow := shoulder + Vector3.DOWN * 0.25 + forward * 0.12
	var along := (point - elbow).normalized()
	return host._palm_basis((along - normal * 0.45).normalized(), -normal)


# -----------------------------------------------------------------------------
# Segment geometry and timing
# -----------------------------------------------------------------------------

## Fills a segment from the state it starts from. Returns an error or "".
func _prepare(seg: Dictionary, state: Dictionary) -> String:
	var step: Dictionary = seg["spec"]
	var at := _where(int(seg["step"]), step)
	if step.has("anchor"):
		state["anchor"] = str(step["anchor"])
	var anchor := str(state["anchor"])
	if not _anchor_local(anchor, state["base"], Vector3.ZERO).is_finite():
		return "%s: no hand anchor named '%s'" % [at, anchor]
	seg["anchor"] = anchor
	seg["base_from"] = state["base"]
	seg["base_to"] = state["base"]
	seg["pose_name"] = str(state["pose"])
	seg["basis_from"] = state["basis"]
	seg["basis_to"] = state["basis"]
	seg["pinch_from"] = float(state["pinch"])
	seg["look_from"] = state.get("look", {})
	match str(seg["kind"]):
		"microgesture":
			return _prepare_microgesture(seg, state)
		"press-hold":
			var hold_at: Vector3 = state["press_point"]
			seg["path"] = ArcPath.new(hold_at, hold_at)
			seg["path_start"] = 0.0
			seg["path_end"] = 0.0
			seg["duration"] = float(step["press"]["hold"])
			seg["grasp"] = state["grasp"]
			if bool(seg.get("next_places", false)):
				var press: Dictionary = step["press"]
				_auto_depart = {"direction": state["press_normal"], "distance": float(press["retract"]) + float(press["depth"]) + 0.04}
			return ""
		"retract":
			var from: Vector3 = state["press_point"]
			var to: Vector3 = state["press_release"]
			seg["path"] = ArcPath.new(from, to)
			seg["easing"] = "minimum-jerk"
			seg["path_start"] = 0.0
			seg["path_end"] = RETRACT_S
			seg["duration"] = RETRACT_S
			seg["grasp"] = state["grasp"]
			seg["target"] = to
			_auto_depart = {"direction": state["press_normal"], "distance": 0.04}
			return ""
	return _prepare_move(seg, state, step, at)


func _prepare_move(seg: Dictionary, state: Dictionary, step: Dictionary, at: String) -> String:
	var anchor := str(seg["anchor"])
	var kind := str(seg["kind"])
	var places := kind == "move" or kind == "press"
	var pinch_now := float(state["pinch"])
	var pinched_now := pinch_now >= 0.5
	var closes := step.has("pinch") and _pinch_value(step["pinch"]) >= CLOSED_PINCH
	var releases := step.has("pinch") and _pinch_value(step["pinch"]) < RELEASE_PINCH and pinched_now

	# Pose: explicit; else a pinch closing on a target folds the free fingers.
	var pose_change := false
	var pose_window := Vector2(0.0, 1.0)
	if step.has("pose") or step.has("fingers") or closes:
		var spec: Variant = step.get("pose", null)
		var pose_name := str(state["pose"])
		var base_to: Array = state["base"]
		if spec != null:
			pose_name = str(spec.get("value", "")) if spec is Dictionary else str(spec)
			base_to = host._named_pose(hand, pose_name)
			if base_to.is_empty():
				return "%s: no pose named '%s' - see list_gestures" % [at, pose_name]
			if spec is Dictionary:
				pose_window = Vector2(clampf(float(spec.get("start", 0.0)), 0.0, 1.0), 1.0)
				pose_window.y = clampf(float(spec.get("end", 1.0)), pose_window.x, 1.0)
		var fingers: Dictionary = step.get("fingers", {})
		if fingers.is_empty() and closes:
			for finger in PINCH_CURL:
				fingers[finger] = {"to": "fist", "weight": PINCH_CURL[finger]}
			if spec == null:
				pose_window = Vector2(0.1, 0.7)
		if not fingers.is_empty():
			base_to = host._with_fingers(hand, base_to, fingers)
			if base_to.is_empty():
				return "%s: the fingers could not be shaped (see the error before this)" % at
		pose_change = base_to != state["base"]
		seg["base_to"] = base_to
		seg["pose_name"] = pose_name
	# The grasp point belongs to the hand shape the step ends in, so the object
	# sits between the tips when they meet.
	seg["grasp"] = _grasp_local(seg["base_to"]) if anchor == "grasp" or closes else state["grasp"]
	if not (seg["grasp"] as Vector3).is_finite():
		seg["grasp"] = _grasp_local(seg["base_to"])

	# The path starts at the anchor where it is now, in the shape the hand ends in
	# for a grasp (the hand does not jump to a new anchor; the anchor rides with it).
	var start_state := state.duplicate()
	start_state["grasp"] = seg["grasp"]
	var start := _anchor_world(start_state, anchor)
	var end := start
	var normal: Vector3 = Vector3.INF
	var start_tangent := {}
	var end_tangent := {}
	# Lifting off a press or a release: the finger leaves at once, unled by the head.
	var leaving_contact := false
	if places:
		var placement: Variant = _placement(step, state)
		if placement is String:
			return "%s: %s" % [at, placement]
		end = placement["point"]
		normal = placement["normal"]
		if kind == "press":
			if not normal.is_finite():
				return "%s: press needs the surface normal - name a target whose drive_hint() gives approach and point, or give a position with a normal" % at
			var press: Dictionary = step["press"]
			end -= normal * float(press["depth"])
			var release: Vector3 = placement.get("release", Vector3.INF)
			state["press_point"] = end
			state["press_normal"] = normal
			state["press_release"] = release if release.is_finite() else end + normal * float(press["retract"])
			var approach: Vector3 = placement.get("approach", Vector3.INF)
			var approach_distance := approach.distance_to(end) if approach.is_finite() \
					else float(press["retract"]) + float(press["depth"])
			end_tangent = {"direction": normal, "distance": approach_distance}
		elif step.has("approach"):
			var spec_a: Dictionary = step["approach"]
			var dir := Vector3.UP if pinched_now else (normal if normal.is_finite() else Vector3.INF)
			if spec_a.has("normal"):
				dir = host._direction(spec_a["normal"], end)
			if not dir.is_finite():
				dir = ((_shoulder() - end).normalized())
			end_tangent = {"direction": dir.normalized(), "distance": float(spec_a.get("distance", 0.05))}
		# Lift-off: the step's own `depart`, else the one a press or release left.
		if step.has("depart"):
			var spec_d: Dictionary = step["depart"]
			var ddir := Vector3.UP
			if spec_d.has("normal"):
				ddir = host._direction(spec_d["normal"], start)
			start_tangent = {"direction": ddir.normalized(), "distance": float(spec_d.get("distance", 0.05))}
		elif not _auto_depart.is_empty():
			start_tangent = _auto_depart.duplicate()
			leaving_contact = true
		_auto_depart = {}
	elif releases and not bool(seg.get("next_places", false)):
		# Letting go: the fingers open first, then the hand lifts off.
		end = start + Vector3.UP * 0.035
	if releases:
		_auto_depart = {"direction": Vector3.UP, "distance": 0.03}
	var path := ArcPath.new(start, end, start_tangent, end_tangent)
	seg["path"] = path
	seg["target"] = end

	# Orientation: explicit; else a natural reach to a new placement with the
	# pinch open; else, while holding, turn with the carry about the vertical
	# only, so the held object stays upright; else hold.
	var basis_to: Basis = state["basis"]
	if step.has("orientation"):
		basis_to = host._orient_basis(hand, step["orientation"], end)
	elif kind == "press":
		basis_to = _press_basis(end, normal)
	elif places and not pinched_now:
		basis_to = host._reach_basis(hand, end)
	elif places and pinched_now:
		var shoulder := _shoulder()
		var yaw_of := func(p: Vector3) -> float: return atan2(-(p.x - shoulder.x), -(p.z - shoulder.z))
		basis_to = Basis(Vector3.UP, (float(yaw_of.call(end)) - float(yaw_of.call(start))) * 0.6) * basis_to
	seg["basis_to"] = basis_to.orthonormalized()

	# Gaze: the head turns part of the way toward where the hand goes, leading
	# a large reach.
	var lead := 0.0
	seg["head_end"] = 0.0
	if gaze == "follow" and places and not (state.get("look", {}) as Dictionary).is_empty():
		var look: Dictionary = state["look"]
		var eye: Vector3 = look["eye"]
		var from_dir := ((look["at"] as Vector3) - eye).normalized()
		var to_dir := (end - eye).normalized()
		var turn := rad_to_deg(from_dir.angle_to(to_dir))
		# People don't watch their hand drop to their side.
		if rad_to_deg(asin(clampf(to_dir.y, -1.0, 1.0))) > -65.0:
			var shared := from_dir.slerp(to_dir, GAZE_HEAD_SHARE).normalized()
			seg["look_to"] = {"eye": eye, "at": eye + shared}
			seg["head_end"] = clampf(0.25 + turn / 100.0, 0.3, 0.55)
			if turn > 8.0 and kind != "press" and not pinched_now and not leaving_contact:
				lead = HEAD_LEAD_S

	var rotation := _angle_deg(state["basis"], seg["basis_to"])
	var move_seconds := 0.3
	if step.has("duration") and str(step["duration"]) != "auto":
		move_seconds = maxf(0.0, float(step["duration"]))
	elif places or pose_change or rotation > 1.0 or releases:
		move_seconds = auto_move_seconds(path.length, rotation, pose_change)
	seg["easing"] = "reach" if places else "minimum-jerk"
	seg["path_start"] = lead
	seg["path_end"] = lead + move_seconds
	if releases and not bool(seg.get("next_places", false)):
		# Lift only once the opening fingers have passed the release level.
		seg["path_start"] = lead + move_seconds * 0.6
		seg["path_end"] = lead + move_seconds + 0.15
	var total := lead + move_seconds

	# Pinch.
	seg["pinch_to"] = pinch_now
	if step.has("pinch"):
		var p: Variant = step["pinch"]
		seg["pinch_to"] = _pinch_value(p)
		if p is Dictionary and str((p as Dictionary).get("at", "")) == "arrival":
			# Pre-shape to a ~5 cm aperture, then close gently as the hand settles,
			# timed so the pinch passes the press level as the hand arrives.
			var close := minf(PINCH_CLOSE_S, maxf(0.15, move_seconds * 0.45))
			var arrival := lead + move_seconds
			var close_start := maxf(lead, arrival - close * 0.7)
			seg["pinch_window"] = Vector2(close_start, close_start + close)
			if pinch_now < PRESHAPE_PINCH:
				seg["preshape"] = Vector2(lead + move_seconds * 0.25, maxf(lead + move_seconds * 0.25, close_start))
			total = close_start + close + PINCH_HOLD_S
		else:
			var window := Vector2(0.0, 1.0)
			if p is Dictionary:
				window = Vector2(clampf(float(p.get("start", 0.0)), 0.0, 1.0), 1.0)
				window.y = clampf(float(p.get("end", 1.0)), window.x, 1.0)
			var span := move_seconds if move_seconds > 0.0 else 0.15
			seg["pinch_window"] = Vector2(lead + window.x * span, lead + window.y * span)
			total = maxf(total, float(seg["pinch_window"].y))
	if pose_change:
		var pw := Vector2(lead + pose_window.x * move_seconds, lead + pose_window.y * move_seconds)
		if kind == "press":
			# The finger is straight before it touches anything.
			pw.y = minf(pw.y, lead + move_seconds * 0.6)
			pw.x = minf(pw.x, pw.y)
		elif pw.y - pw.x < 0.2 and move_seconds > 0.0:
			pw.y = pw.x + 0.2
			total = maxf(total, pw.y)
		seg["pose_window"] = pw
	seg["duration"] = maxf(total, float(seg["path_end"]))
	return ""


func _prepare_microgesture(seg: Dictionary, state: Dictionary) -> String:
	var spec: Variant = seg["spec"]["microgesture"]
	var kind := str(spec.get("gesture", "")) if spec is Dictionary else str(spec)
	kind = kind.replace("-", "_").replace("thumb_", "")
	if not (kind in ["tap", "swipe_forward", "swipe_backward", "swipe_left", "swipe_right"]):
		return "%s: no microgesture '%s'. One of tap, swipe-forward, swipe-backward, swipe-left, swipe-right" % [
				_where(int(seg["step"]), seg["spec"]), kind]
	if float(state["pinch"]) >= CLOSED_PINCH:
		return "%s: the hand is pinching; open the pinch (pinch: 0) in a step before the microgesture" % _where(int(seg["step"]), seg["spec"])
	seg["micro"] = {
		"gesture": kind,
		"seconds": float(spec.get("seconds", 0.3)) if spec is Dictionary else 0.3,
		"warmup_frames": int(spec.get("warmup_frames", 100)) if spec is Dictionary else 100,
	}
	seg["base_to"] = host._pose_math.fk_pose(host._bind[hand]["rel"], host._bind[hand]["curl_axes"], host._pose_math.MICROGESTURE_CURLS)
	seg["pose_name"] = "microgesture"
	seg["pose_window"] = Vector2(0.0, MICRO_READY_S)
	seg["pinch_to"] = 0.0
	seg["pinch_window"] = Vector2(0.0, MICRO_READY_S)
	var here := _anchor_world(state, str(state["anchor"]))
	seg["path"] = ArcPath.new(here, here)
	seg["path_start"] = 0.0
	seg["path_end"] = 0.0
	seg["grasp"] = state["grasp"]
	# The motion itself runs on the actuator's microgesture player, whose warm-up
	# is counted in frames; the segment ends when the player does.
	seg["duration"] = MICRO_READY_S
	return ""


func _shoulder() -> Vector3:
	var head: Dictionary = host._head_frame()
	var outward := 0.18 if hand == XRInputAdapter.Hand.RIGHT else -0.18
	return (head["eye"] as Vector3) + (head["right"] as Vector3) * outward + Vector3.DOWN * 0.25 \
			- (head["forward"] as Vector3) * 0.05


# -----------------------------------------------------------------------------
# One frame of a segment
# -----------------------------------------------------------------------------

func _window_weight(window: Variant, t: float, easing := "minimum-jerk") -> float:
	if window == null:
		return 1.0
	var w: Vector2 = window
	if w.y <= w.x:
		return 1.0 if t >= w.x else 0.0
	return ease_by(easing, (t - w.x) / (w.y - w.x))


## The hand at `t` seconds into a segment: {base, pinch, joints, basis, wrist}.
func _frame(seg: Dictionary, t: float) -> Dictionary:
	var base: Array = seg["base_from"]
	if seg.has("pose_window"):
		var w := _window_weight(seg["pose_window"], t)
		if w >= 1.0:
			base = seg["base_to"]
		elif w > 0.0:
			var targets := {}
			for finger in host._pose_math.FINGER_NAMES:
				targets[finger] = {"joints": seg["base_to"], "weight": w}
			base = host._pose_math.blend_pose(seg["base_from"], targets)
	var pinch := float(seg["pinch_from"])
	if seg.has("pinch_window"):
		var from := pinch
		if seg.has("preshape"):
			var pre: Vector2 = seg["preshape"]
			from = lerpf(pinch, PRESHAPE_PINCH, _window_weight(pre, t))
		pinch = lerpf(from, float(seg["pinch_to"]), _window_weight(seg["pinch_window"], t))
	var joints := _pinched(base, pinch)
	var start := float(seg["path_start"])
	var end := float(seg["path_end"])
	var s := 1.0 if end <= start else ease_by(str(seg.get("easing", "minimum-jerk")), (t - start) / (end - start))
	if end > start and t < start:
		s = 0.0
	var basis: Basis = (seg["basis_from"] as Basis).slerp(seg["basis_to"], ease_by("minimum-jerk", (t - start) / maxf(0.0001, end - start)) if end > start else 1.0)
	var point: Vector3 = (seg["path"] as ArcPath).at(s)
	var local := _anchor_local(str(seg["anchor"]), joints, seg["grasp"])
	return {
		"base": base,
		"pinch": pinch,
		"joints": joints,
		"basis": basis,
		"wrist": point - (basis * _align()) * local,
	}


func _look_at(seg: Dictionary, t: float) -> Dictionary:
	if not seg.has("look_to") or (seg["look_from"] as Dictionary).is_empty():
		return {}
	var from: Dictionary = seg["look_from"]
	var to: Dictionary = seg["look_to"]
	var w := _window_weight(Vector2(0.0, float(seg["head_end"])), t)
	var eye: Vector3 = from["eye"]
	var a := ((from["at"] as Vector3) - eye).normalized()
	var b := ((to["at"] as Vector3) - eye).normalized()
	return {"eye": eye, "at": eye + a.slerp(b, w)}


func _show(seg: Dictionary, frame: Dictionary, t: float) -> void:
	host._hand_state[hand] = {"joints": frame["joints"], "pose": seg["pose_name"]}
	host._sequence_hands[hand] = {"joints": frame["joints"], "base": frame["base"], "pinch": frame["pinch"],
			"anchor": seg["anchor"], "grasp": seg["grasp"]}
	host._held_basis[hand] = frame["basis"]
	host._last_pos[clampi(hand, 0, 1)] = frame["wrist"]
	host._held_aim[clampi(hand, 0, 1)] = frame["wrist"]
	host._publish_pose(hand, frame["wrist"], frame["wrist"])
	host._publish_hand(hand)
	var look := _look_at(seg, t)
	if not look.is_empty():
		host._held_view = {"eye": look["eye"], "target": look["at"]}
		host._apply_view(look["eye"], look["at"])


## The state a segment leaves for the next.
func _state_after(seg: Dictionary, frame: Dictionary, state: Dictionary) -> Dictionary:
	var out := state.duplicate()
	out["anchor"] = seg["anchor"]
	out["base"] = frame["base"]
	out["pinch"] = frame["pinch"]
	out["basis"] = frame["basis"]
	out["wrist"] = frame["wrist"]
	out["grasp"] = seg["grasp"]
	out["pose"] = seg["pose_name"]
	if seg.has("look_to"):
		out["look"] = _look_at(seg, float(seg["duration"]))
	return out


# -----------------------------------------------------------------------------
# Running
# -----------------------------------------------------------------------------

## A segment's length for a plan. A microgesture's warm-up is counted in frames,
## so its length depends on the frame rate the run will have; this one's.
func _planned_seconds(seg: Dictionary) -> float:
	if seg["kind"] != "microgesture":
		return float(seg["duration"])
	var micro: Dictionary = seg["micro"]
	return float(seg["duration"]) + int(micro["warmup_frames"]) * host.get_process_delta_time() + float(micro["seconds"])


## Every segment, prepared against where the hand would be by then, without
## moving anything. Targets are read now, so a plan of a scene that changes as
## it runs can differ from the run.
func plan_only() -> Variant:
	var state := _read_live(false)
	var out: Array = []
	var total := 0.0
	for seg in segments:
		var err := _prepare(seg, state)
		if not err.is_empty():
			return err
		var frame := _frame(seg, float(seg["duration"]))
		var start: Vector3 = (seg["path"] as ArcPath).at(0.0)
		var end: Vector3 = (seg["path"] as ArcPath).at(1.0)
		out.append({
			"step": seg["step"],
			"label": seg["label"],
			"kind": seg["kind"],
			"anchor": seg["anchor"],
			"pose": seg["pose_name"],
			"pinch": snappedf(float(frame["pinch"]), 0.01),
			"seconds": snappedf(_planned_seconds(seg), 0.001),
			"from": [snappedf(start.x, 0.001), snappedf(start.y, 0.001), snappedf(start.z, 0.001)],
			"to": [snappedf(end.x, 0.001), snappedf(end.y, 0.001), snappedf(end.z, 0.001)],
			"path_m": snappedf((seg["path"] as ArcPath).length, 0.001),
		})
		total += _planned_seconds(seg)
		state = _state_after(seg, frame, state)
	return {"segments": out, "seconds": snappedf(total, 0.001)}


## Advances by `delta` seconds of scene time. Each segment's end state is shown
## for one frame before the next begins (except inside a press, where contact
## time matters), and a frame's leftover time carries into the next segment.
func tick(delta: float) -> void:
	if finished:
		return
	var remaining := minf(delta, MAX_FRAME_S) + _carry
	_carry = 0.0
	if _ending:
		_finish()
		return
	if _index < 0 or _stall:
		_stall = false
		if not _advance():
			return
	while true:
		var seg: Dictionary = segments[_index]
		if seg["kind"] == "microgesture" and seg.has("micro_started"):
			# The player owns the hand until its motion is done; its time is the
			# sequence's time too.
			_clock += remaining
			if host._micro.has(hand):
				return
			_close_step(seg)
			if _index == segments.size() - 1:
				_ending = true
				return
			_stall = true
			return
		var left := float(seg["duration"]) - _seg_time
		var used := minf(remaining, left)
		_seg_time += used
		_clock += used
		remaining -= used
		_show(seg, _frame(seg, _seg_time), _seg_time)
		if _seg_time < float(seg["duration"]) - 0.000001:
			return
		if seg["kind"] == "microgesture":
			# Ready: hand the thumb to the player.
			seg["micro_started"] = true
			var micro: Dictionary = seg["micro"]
			host._start_microgesture(hand, str(micro["gesture"]), float(micro["seconds"]), int(micro["warmup_frames"]))
			return
		_close_step(seg)
		if _index == segments.size() - 1:
			# Show the end for a frame so the app sees the last edge first.
			_ending = true
			_carry = remaining
			return
		if bool(seg["stall_after"]):
			_stall = true
			_carry = remaining
			return
		if not _advance():
			return


func _advance() -> bool:
	_index += 1
	_seg_time = 0.0
	var seg: Dictionary = segments[_index]
	_state = _read_live() if _index == 0 or _state.is_empty() else _live_continuation()
	var err := _prepare(seg, _state)
	if not err.is_empty():
		host._send({"type": "event", "error": "sequence: %s" % err})
		finished = true
		host._send_reading("sequence stopped at %s" % seg["label"])
		return false
	if _index == 0 or int(segments[_index - 1]["step"]) != int(seg["step"]):
		host._send_reading("sequence %s started t=%.3f" % [seg["label"], _clock])
	return true


## The state the next segment starts from, as the hand actually is.
func _live_continuation() -> Dictionary:
	var live := _read_live()
	for key in ["anchor", "press_point", "press_normal", "press_release"]:
		if _state.has(key):
			live[key] = _state[key]
	return live


func _close_step(seg: Dictionary) -> void:
	var last := _index == segments.size() - 1 or int(segments[_index + 1]["step"]) != int(seg["step"])
	if last:
		host._send_reading("sequence %s done t=%.3f" % [seg["label"], _clock])


func _finish() -> void:
	finished = true
	host._send_reading("sequence finished steps=%d t=%.3f" % [segments.back()["step"] + 1, _clock])
