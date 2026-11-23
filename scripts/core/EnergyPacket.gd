class_name EnergyPacket
extends RefCounted

enum SynergyType {
	RAW, FIRE, ICE, LIGHTNING, VORTEX, POISON, EXPLOSION, KINETIC, PIERCE, VAMPIRIC, NUCLEAR
}

# These are project-defined design limits, not an engine constraint -
# nothing in Godot caps a float. Raised from the original 30,000/100 to
# give real headroom for stacked-Accumulator "capacitor bank" volleys
# (see AccumulatorTile.gd / Mech._get_adjacent_accumulator_bonus) to keep
# growing instead of plateauing well short of what a big investment should
# feel like. Defined once here (previously the 30000 cap was ALSO
# duplicated as a literal inside amplify() below - a classic way for two
# copies of the same limit to quietly drift apart) so raising it again
# later is a one-line change.
#
# NORMAL_MAGNITUDE_CAP is the effective ceiling any tile that isn't Mythic
# rarity will ever pass along - Mech._simulate_grid/GarageSimulationRunner.
# _advance_step enforce this at the moment a packet ENTERS a non-Mythic
# tile: only NORMAL_MAGNITUDE_CAP worth continues in (via split()), the
# rest reflects back the way it came. A packet that stays entirely within
# Mythic-rarity tiles (a "closed annex" bouncing energy back on itself, or
# just a straight all-Mythic path) is never touched by that rule and can
# keep building all the way up to MAX_MAGNITUDE - per the user: "if every
# piece of that loop is mythic it goes up to 600000, if it hits anything
# non mythic it does a split, 150000 goes to the non mythic tile, the rest
# bounces back."
const NORMAL_MAGNITUDE_CAP = 150000.0
const MAX_MAGNITUDE = 600000.0
const MAX_CHARGE_REQUIRED = 500.0 # ~100s at base fire rate - a genuinely long charge-up for the biggest builds

var magnitude: float = 100.0 :
	set(val):
		magnitude = min(val, MAX_MAGNITUDE)
var synergies: Dictionary = {}

# Resonator Sync (Mythic Resonator only - see ResonatorTile.gd): a
# synergy_type -> strength (0..1-ish, same scale as Projectile.gd's `ratios`)
# map of status-effect PROCS this packet is carrying that did NOT come from
# its own actual elemental composition. A packet with 100% RAW magnitude can
# still carry a "FIRE" entry here picked up from a Resonator's crossed sync
# path, which Projectile.gd applies as the burning status on impact - but
# contributes nothing to damage, color, or dominant-synergy calculations.
# Deliberately separate from `synergies` so "confer effects, not energy" -
# the whole point of Sync - can't accidentally leak into damage math.
var proc_synergies: Dictionary = {}

func add_proc(synergy_type: int, strength: float):
	proc_synergies[synergy_type] = max(proc_synergies.get(synergy_type, 0.0), strength)

var position: HexCoord = null
var direction: int = 0
var is_active: bool = true
var trigger_key: String = "None"
# Set true only at the two bank-charge-dump fire sites (Mech._tick_weapon_
# charges' AI auto-release, PlayerController.fire_charged's hold-1/2/3) -
# the projectile reads this for an exclusive bonus a same-magnitude
# mixed-splitter shot can't reach any other way (see Projectile.gd), so
# Accumulator banking is a real categorical choice, not just a flat
# magnitude buff achievable by piling packets into a splitter. Deliberately
# NOT carried through copy() - set explicitly at the fire site on the
# already-copied packet, since it describes how THIS shot is being
# released, not a property of the packet's own composition.
var is_banked_shot: bool = false
# 1.0 = no penalty. Set below 1.0 by AccumulatorTile.process_energy():
# normal (mouse) fire of an accumulator-fed weapon pays this small
# convenience tax, which shrinks as accumulator rarity/level rises.
# Manual key-dumps (hold 1/2/3 + fire) always deliver full value.
var accumulator_quality: float = 1.0
# Pumped by Mythic Amplifiers in AoE-focus mode: each point grows the
# projectile's visual scale and explosion radius (see Projectile.gd).
var aoe_bonus: float = 0.0
# Accumulated by AccumulatorTile.process_energy WITHOUT modifying the
# packet itself: the through-flowing packet stays "as if there were no
# accumulator" (that's the mouse-fired shot), and these multipliers are
# used at mount collection to build the SEPARATE big charged shot that
# fires only via its 1/2/3 key. See Mech._recalculate_grid.
var acc_charge_mult: float = 1.0
var acc_damage_mult: float = 1.0
# Corporate Sponsorships (task #17): stamped by brand-exclusive weapon mounts
# (currently only Farsight Optics' Sniper Mount, *= 6.0) - final multiplier
# applied to the whole computed max_range in Projectile._calculate_stats(),
# AFTER the kinetic-synergy range bonus, so it stacks multiplicatively with
# kinetic's own range identity rather than replacing it (locked design:
# "I want the x5 and x6 to be able to stack").
var range_mult: float = 1.0
# Accumulator auto-dump (tile config): highest threshold stamped by any
# Accumulator this packet routed through. 0 = manual key fire only; > 0 =
# the banked shot auto-releases at that fraction of full charge (payload
# scaled to the charge actually banked) - see Mech._tick_weapon_charges.
var auto_dump_threshold: float = 0.0
var traversal_steps: int = 0
# True for the excess a non-Mythic tile bounced back (overload reflection); keeps the Garage overload
# marker on the choke tile instead of the tile the excess flows back into.
var reflected: bool = false
# Chopper split factor (see ReverseAccumulatorTile.gd's "Chopper" and
# Mech._get_adjacent_chopper_split_factor) - how many equal shares
# HexTile._fire_combined_projectile/MissileRackTile._fire_combined_
# projectile should peel this packet into at fire time via split() below.
# 1 = no split (default), matches every other Mythic-ability packet stamp.
var chopper_split: int = 1
var charge_required: float = 1.0 :
	set(val):
		charge_required = min(val, MAX_CHARGE_REQUIRED)

func _init(_magnitude: float = 100.0, _position: HexCoord = null):
	magnitude = _magnitude
	position = _position
	synergies[SynergyType.RAW] = magnitude

func get_dominant_synergy() -> int:
	return dominant_synergy_of(synergies)

# Static form of the above, for callers holding a raw synergies Dictionary
# instead of a live EnergyPacket instance (e.g. OrbitingProjectile.setup(),
# which only ever gets a duplicated synergies dict, not a packet).
static func dominant_synergy_of(synergies_dict: Dictionary) -> int:
	if synergies_dict.is_empty():
		return SynergyType.RAW
	var max_syn = SynergyType.RAW
	var max_val = -1.0
	for k in synergies_dict:
		if synergies_dict[k] > max_val:
			max_val = synergies_dict[k]
			max_syn = k
	return max_syn

# Static form of the ratio derivation Projectile._setup used to compute
# inline (ratios[k] = synergies[k] / total_power, RAW=1.0 when total_power
# is zero) - shared with ProjectileBatchPool.gd's spawn() call site so both
# paths use identical math instead of duplicating it.
static func compute_ratios(synergies_dict: Dictionary) -> Dictionary:
	var ratios: Dictionary = {}
	var total_power: float = 0.0
	for k in synergies_dict:
		total_power += synergies_dict[k]
	if total_power <= 0:
		ratios[SynergyType.RAW] = 1.0
	else:
		for k in synergies_dict:
			ratios[k] = synergies_dict[k] / total_power
	return ratios

func total_synergy_magnitude() -> float:
	var total: float = 0.0
	for v in synergies.values():
		total += v
	return total

func add_synergy(synergy_type: int, amount: float):
	var current = synergies.get(synergy_type, 0.0)
	synergies[synergy_type] = current + amount
	magnitude += amount
	_sync_synergies_to_magnitude()

# Batch form of add_synergy() for merging a whole other packet's synergies
# in one pass (see HexTile._fire_combined_projectile's consolidation-buffer
# folding) - _sync_synergies_to_magnitude() is O(n) in the current synergy
# count, so calling add_synergy() once per key in a loop was O(n*k) of
# redundant resyncing (measured as a real, non-trivial share of per-shot
# cost this session - see Status.md's Phase 4 note) where a single resync
# after all k keys are folded in is O(n+k) and produces an identical final
# result (the resync is idempotent/order-independent - it only rescales
# toward the final magnitude, which doesn't change until this whole batch
# is done either way).
func add_synergies_batch(other_synergies: Dictionary):
	for k in other_synergies:
		var amount = other_synergies[k]
		synergies[k] = synergies.get(k, 0.0) + amount
		magnitude += amount
	_sync_synergies_to_magnitude()

func has_synergy(synergy_type: int, min_percentage: float = 0.0) -> bool:
	if magnitude == 0: return false
	var amount = synergies.get(synergy_type, 0.0)
	# A packet carrying NONE of this synergy must never pass, regardless of
	# min_percentage - the old `perc >= min_percentage` let the default
	# min_percentage=0.0 make 0.0 >= 0.0 true for every packet, so callers
	# like MagnetTile/ActuatorTile that check has_synergy(TYPE) with no
	# explicit threshold (meaning "carries ANY of this element") got an
	# unconditional true instead (see DataDrivenTilesCheck.gd's old note on
	# this). Every other case (amount > 0) keeps the original percentage
	# comparison unchanged.
	if amount <= 0.0: return false
	var perc = amount / magnitude
	return perc >= min_percentage

func convert_synergy(from_type: int, to_type: int, percentage: float):
	if not synergies.has(from_type):
		return
	
	var amount = synergies[from_type] * percentage
	synergies[from_type] -= amount
	
	if synergies[from_type] <= 0:
		synergies.erase(from_type)
		
	synergies[to_type] = synergies.get(to_type, 0.0) + amount
	
func amplify(multiplier: float):
	var new_mag = magnitude * multiplier
	if new_mag > MAX_MAGNITUDE and magnitude > 0:
		multiplier = MAX_MAGNITUDE / magnitude
	elif magnitude <= 0:
		multiplier = 1.0
		
	magnitude *= multiplier
	for key in synergies:
		synergies[key] *= multiplier
	_sync_synergies_to_magnitude()

func split(ratio: float) -> EnergyPacket:
	if ratio <= 0.0 or ratio >= 1.0:
		push_error("Split ratio must be between 0 and 1")
		return null
	
	var new_packet = EnergyPacket.new(magnitude * ratio, position)
	new_packet.direction = direction
	new_packet.charge_required = charge_required
	new_packet.accumulator_quality = accumulator_quality
	new_packet.aoe_bonus = aoe_bonus
	new_packet.acc_charge_mult = acc_charge_mult
	new_packet.acc_damage_mult = acc_damage_mult
	new_packet.range_mult = range_mult
	new_packet.chopper_split = chopper_split
	new_packet.synergies.clear()
	for k in synergies:
		new_packet.synergies[k] = synergies[k] * ratio
	new_packet.proc_synergies = proc_synergies.duplicate()

	magnitude *= (1.0 - ratio)
	for k in synergies:
		synergies[k] *= (1.0 - ratio)

	return new_packet

func copy() -> EnergyPacket:
	var new_packet = EnergyPacket.new(magnitude, position)
	new_packet.direction = direction
	new_packet.position = position
	new_packet.is_active = is_active
	new_packet.trigger_key = trigger_key
	new_packet.synergies = synergies.duplicate()
	new_packet.proc_synergies = proc_synergies.duplicate()
	new_packet.traversal_steps = traversal_steps
	new_packet.charge_required = charge_required
	new_packet.accumulator_quality = accumulator_quality
	new_packet.aoe_bonus = aoe_bonus
	new_packet.acc_charge_mult = acc_charge_mult
	new_packet.acc_damage_mult = acc_damage_mult
	new_packet.range_mult = range_mult
	new_packet.auto_dump_threshold = auto_dump_threshold
	new_packet.chopper_split = chopper_split
	return new_packet

func merge(other: EnergyPacket):
	magnitude += other.magnitude
	# Merged streams pay the worse of the two convenience taxes
	accumulator_quality = min(accumulator_quality, other.accumulator_quality)
	aoe_bonus = max(aoe_bonus, other.aoe_bonus)
	# Strongest accumulator stack on any merged path defines the big shot
	acc_charge_mult = max(acc_charge_mult, other.acc_charge_mult)
	acc_damage_mult = max(acc_damage_mult, other.acc_damage_mult)
	range_mult = max(range_mult, other.range_mult)
	auto_dump_threshold = max(auto_dump_threshold, other.auto_dump_threshold)
	chopper_split = max(chopper_split, other.chopper_split)
	for k in other.synergies:
		synergies[k] = synergies.get(k, 0.0) + other.synergies[k]
	for k in other.proc_synergies:
		proc_synergies[k] = max(proc_synergies.get(k, 0.0), other.proc_synergies[k])
	_sync_synergies_to_magnitude()

# `magnitude` has a clamping setter (capped at MAX_MAGNITUDE), but the
# `synergies` dict is just plain float values with no such cap - add_synergy()
# and merge() above both add directly into it. On a normal single call that's
# fine (both grow together), but across the up to 100 routing steps a packet
# can take in Mech._simulate_grid() - especially in an Amplifier/Resonator
# feedback loop - repeated adds/merges kept inflating `synergies` even after
# `magnitude` had long since saturated at its cap, since nothing ever pulled
# the dict back down to match. The two totally decoupled over enough loop
# iterations: real damage (which reads `magnitude`) stayed sane, but the
# Garage's per-element OUTPUT stats (which sum `synergies`) showed absurd
# ~1e21-scale numbers. Rescales the whole dict proportionally back down
# whenever it's grown past what `magnitude` actually represents, so the two
# can never drift apart no matter how many loop iterations feed into this.
func _sync_synergies_to_magnitude():
	var total = 0.0
	for v in synergies.values():
		total += v
	if total <= 0.0:
		return
	# Small tolerance so ordinary floating-point rounding noise doesn't
	# trigger a rescale (and the sqrt-of-nothing edge case above already
	# bails out when there's nothing to rescale).
	if total > magnitude * 1.0001:
		var factor = magnitude / total
		for k in synergies:
			synergies[k] *= factor

func _to_string() -> String:
	return "EnergyPacket(mag: " + str(magnitude) + ")"

# Canonical synergy id <-> element-name-string conversion. Order MUST match
# the SynergyType enum above. These strings are the game's element ids in
# damage/telemetry paths (Mech.apply_damage's `element`, SquadDirector's
# usage dicts, SHIELD_COUNTER_WHEEL keys...) - before these helpers existed,
# five call sites kept hand-written copies of this table and three of them
# had silently drifted onto DIFFERENT numberings, breaking the shield
# rock-paper-scissors and the director's shield counter-doctrine.
# Synergies G itself plays with (ids 0..9). NUCLEAR (10) exists for Pixbots-3D;
# G's cycling tiles and per-synergy arrays stay on the classic ten.
const CLASSIC_COUNT = 10
const SYNERGY_NAMES = ["RAW", "FIRE", "ICE", "LIGHTNING", "VORTEX", "POISON", "EXPLOSION", "KINETIC", "PIERCE", "VAMPIRIC", "NUCLEAR"]

static func element_name(id: int) -> String:
	if id >= 0 and id < SYNERGY_NAMES.size():
		return SYNERGY_NAMES[id]
	return "RAW"

# Returns the SynergyType id, or -1 for an unknown string ("RAW" returns 0).
static func element_id(name: String) -> int:
	return SYNERGY_NAMES.find(name)

static func get_color_for_synergy(synergy: int) -> Color:
	match synergy:
		SynergyType.RAW: return Color(1, 1, 1) # White
		SynergyType.FIRE: return Color(1, 0.4, 0) # Orange/Red
		SynergyType.ICE: return Color(0, 0.8, 1) # Cyan
		SynergyType.LIGHTNING: return Color(1, 1, 0) # Yellow
		SynergyType.VORTEX: return Color(0.6, 0, 1) # Purple
		SynergyType.POISON: return Color(0, 1, 0.2) # Green
		SynergyType.EXPLOSION: return Color(1, 0.2, 0.2) # Bright Red
		SynergyType.KINETIC: return Color(0.7, 0.7, 0.8) # Grey
		SynergyType.PIERCE: return Color(0.9, 0.9, 1.0) # Bright Silver
		SynergyType.VAMPIRIC: return Color(0.8, 0, 0.3) # Crimson
		SynergyType.NUCLEAR: return Color(0.75, 1.0, 0.1) # Reactor yellow-green
	return Color(1, 1, 1)

static func get_color_blend(syn_dict: Dictionary) -> Color:
	if syn_dict.is_empty(): return Color(1, 1, 1)
	var total = 0.0
	for v in syn_dict.values(): total += v
	if total <= 0: return Color(1, 1, 1)
	
	var r = 0.0; var g = 0.0; var b = 0.0
	for k in syn_dict.keys():
		var weight = syn_dict[k] / total
		var c = get_color_for_synergy(k)
		r += c.r * weight
		g += c.g * weight
		b += c.b * weight
	
	return Color(r, g, b)
