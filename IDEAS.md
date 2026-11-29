# Ideas

Things to try later. Not committed to, not scheduled.

## A clock (real-world time)

Show the real time somewhere in the game, since a headset hides your phone and the room.

- A wristwatch on the left arm (the skin arm already draws there), glance at it like a real watch.
- Or a small digital readout in the inventory panel.
- Or on an item, e.g. VoxeLibre's in-game clock item could show real time alongside the day/night dial.

## Dowse for whatever you're holding

Diamond dowsing always looks for diamond ore. Instead, look for the ore that matches what's in your hand:

- Diamonds, or a diamond tool/armor: diamond ore.
- Iron ore, an iron ingot, or an iron tool: iron ore.
- Same pattern for gold, coal, copper, redstone, lapis, emerald.
- Empty hand or something with no ore: keep diamonds as the default (or no target).

`nearestDiamond()` already scans for a fixed pair of node names (stone and deepslate variants); this would pick that pair from the wielded item's name.

## Controller touch sensors

The Sense controllers report "finger on" for the stick, A, B, grip and trigger on each hand (not Menu, and no hover). Only the per-hand Spatial Controller path reads it; the merged gamepad has none, so every idea here needs a no-touch fallback.

Grip and trigger are touched almost all the time while holding the controller, so they mean little on their own. The useful signals are a finger lifting off, or the thumb moving onto a face button.

Already in: right-stick drift guard, wrist-twist hotbar (thumb across both left face buttons), raise-to-mouth eating.

### Point to inspect

Lift the right index finger off the trigger (grip still touched) and a short, faint beam comes out of the fingertip, with a label naming the block or mob it hits and a hint like "needs a stone pickaxe". Put the finger back and it goes away.

The raycasts exist (`client.world.raycast`, `client.objects.raycastEntity`), labels can reuse the formspec text layers, and dig rules come from `digParamsFor`. Risk: digging aims with the head, so a second pointer could confuse; players who rest the finger beside the trigger would see it constantly, so it needs an off switch.

### Controllers down, game pauses

No touch on any sensor for about 2 seconds: a "Paused" notice, hands fade; pick one up to resume. On a server the world can't pause, so there it only stops input. Only arm it if the controllers were touched recently (keyboard-only players never touch anything), and a loose grip on a long walk must still count as held.

### Button hints

Rest a thumb on a face button for about half a second and a small tag appears by that hand: "Inventory", "Next item: Torch". Trigger and grip only after about a second, since fingers rest there. A per-button use count in `UserDefaults` retires each hint once you've used it a few times.

### Preview the next hotbar item

Rest the left thumb on B and the next slot's item shows as a faded ghost in the right hand, with its name; A shows the previous one. Needs about 200 ms of steady touch so it doesn't flicker as the thumb passes. Overlaps the wrist-twist hotbar, which already uses a thumb resting on both buttons.

### Ghost block before placing

Holding a placeable block, lift the right index finger and a see-through copy shows where it would go, facing the way it will land. `performPlace` and `predictedParam2` already do the math. "Finger lifted" as the signal is a guess about how people hold the controller; the fallback is to show it whenever a block is held and hide it while digging.

### Safety touch for dropping a stack

Trigger + grip drops the whole stack only with the thumb off the stick; thumb on the stick drops one. `dropWielded(single:)` already takes the flag. Only worth it if stacks actually get lost to a stray chord.

### Aim arc for bows

Holding a drawn bow or crossbow, lift the index finger to show where the arrow would land. The arrow speed and drag have to match VoxeLibre's or the arc lies, and on shared servers it's an unfair aid, so creative-only or a setting.

### Rest instead of squeeze for long holds

After pressing the grip to eat, draw a bow, raise a shield or use the spyglass, a finger resting on the grip keeps the action going, so your hand can relax. Only for those items, only for one action, and never feeding place-repeat. Opt-in.

### One-handed sprint and sneak

A setting for players who find holding the left grip tiring: index finger off the jump trigger plus stick fully forward sprints; thumb resting on left A while walking sneaks. Clashes with A being "previous hotbar slot", so it's fragile; needs trying on device.

### Minimap follow-ups

The upper-right minimap (pause menu) repaints the whole 64x64 disk when you change node; scrolling the cached columns instead would make it near free. Zoom steps (hold a button, or a menu line), dots for nearby mobs and other players, a marker for the bed and for the spawn, and a cave mode that scans from your feet down when the surface is out of range (deep caves show nothing now).

## Third person / tabletop diorama (shelved 2026-11-29)

Eric's idea: play from outside the character. Two shapes were studied (task notes from 2026-11-29):

- **Rear-camera panel.** The world rendered from 3 m behind and 1 m above the character into a texture (the spyglass's `encodeCamera` path does this already), shown on a floating panel toggled from the pause menu, with a self-avatar (our player entity has our skin and the standard model; its position is stale by design, pose it from our feet and body yaw). No comfort cost, hands and pointer unchanged. About a day. True third person (eye moved behind the body) is not worth building in VR: head detached from hands, sickness risk.
- **Tabletop box.** Eric's picture: passthrough, a 3D box with the ground and precipitation inside, like ForeFlight Voyager's airport scene. `PlayerState.scale` is one constant used at 32 sites, so the scale is cheap; `PlayerState.origin()` must become feet minus a box anchor. Route A, a mixed-immersion space with our Metal renderer: alpha clear, no sky, draw only nodes inside the box, rain/snow particles clipped to it, controller ray for dig/place, 3-4 days, but exclusive (other apps' windows hidden). Route B, a real shared-space volume: RealityKit only (Metal and controller tracking need an immersive space), meshes converted with a flattened atlas, gaze+pinch, 1-2 weeks. Suggested box ~40x40 nodes at 3-4 cm, 20 deep as a cross-section, character centred. Recommendation was route A first; its scale/anchor/clip/avatar carry over to B.
