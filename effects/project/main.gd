extends Node3D
# Goes through Forward+'s effects one after another in a fixed scene, saves a picture of each to $SHOTS and quits. ONLY=name,name: just those.
# Run with --fixed-fps 60, so that every machine draws the same frames.
var env := Environment.new()
var world := WorldEnvironment.new()
var sun := DirectionalLight3D.new()
var omni := OmniLight3D.new()
var spot := SpotLight3D.new()
var probe := ReflectionProbe.new()
var decal := Decal.new()
var particles := GPUParticles3D.new()
var special: Array[MeshInstance3D] = []
var cam := Camera3D.new()
var frames := 0
var at := -1
var steps: Array = []

func mesh(m: Mesh, pos: Vector3, mat: Material) -> MeshInstance3D:
	var i := MeshInstance3D.new()
	i.mesh = m
	i.material_override = mat
	i.position = pos
	i.gi_mode = GeometryInstance3D.GI_MODE_STATIC
	add_child(i)
	return i
func material(color: Color, rough := 0.6, metal := 0.0) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.roughness = rough
	m.metallic = metal
	return m
func box(size: Vector3) -> BoxMesh:
	var b := BoxMesh.new()
	b.size = size
	return b
func ball(r: float) -> SphereMesh:
	var s := SphereMesh.new()
	s.radius = r
	s.height = 2 * r
	return s

func _ready() -> void:
	seed(1)
	add_child(cam)
	cam.look_at_from_position(Vector3(0, 3.2, 7), Vector3(0, 0.7, 0))
	cam.fov = 55
	mesh(box(Vector3(14, 0.2, 14)), Vector3(0, -0.1, 0), material(Color(0.7, 0.7, 0.7), 0.25))
	mesh(box(Vector3(14, 5, 0.2)), Vector3(0, 2.5, -4), material(Color(0.8, 0.75, 0.6)))
	mesh(box(Vector3(0.2, 5, 8)), Vector3(-5, 2.5, 0), material(Color(0.9, 0.15, 0.1)))
	mesh(box(Vector3(0.2, 5, 8)), Vector3(5, 2.5, 0), material(Color(0.1, 0.8, 0.2)))
	for i in range(5):
		mesh(ball(0.5), Vector3(i * 1.5 - 3, 0.5, 0), material(Color.from_hsv(i / 5.0, 0.7, 0.9), i * 0.25, i % 2))
	mesh(box(Vector3(1, 1, 1)), Vector3(-2, 0.5, -2), material(Color(0.9, 0.9, 0.9)))
	mesh(box(Vector3(0.8, 2.4, 0.8)), Vector3(1.8, 1.2, -2.2), material(Color(0.5, 0.6, 0.9)))
	var lamp := material(Color(0, 0, 0))
	lamp.emission_enabled = true
	lamp.emission = Color(1, 0.6, 0.2)
	lamp.emission_energy_multiplier = 6
	mesh(box(Vector3(0.6, 0.6, 0.6)), Vector3(0, 0.3, 2), lamp)
	var glass := material(Color(0.6, 0.8, 1, 0.35), 0.05)
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mesh(ball(0.6), Vector3(2.8, 0.6, 2), glass)
	var picture := Image.create_empty(64, 64, true, Image.FORMAT_RGBA8)
	for y in range(64):
		for x in range(64):
			picture.set_pixel(x, y, Color.from_hsv(x / 64.0, 1, 1) if (x / 8 + y / 8) % 2 else Color(1, 1, 1))
	picture.generate_mipmaps()
	var checks := ImageTexture.create_from_image(picture)
	for k in range(4):
		var m := material(Color(0.8, 0.3, 0.3), 0.35, 0.5)
		if k == 0:
			m.clearcoat_enabled = true
			m.anisotropy_enabled = true
			m.anisotropy = 0.8
		elif k == 1:
			m.metallic = 0
			m.subsurf_scatter_enabled = true
			m.subsurf_scatter_strength = 0.8
		elif k == 2:
			m.refraction_enabled = true
			m.refraction_scale = 0.2
			m.metallic = 0
		else:
			m.rim_enabled = true
			m.albedo_texture = checks
			m.uv1_triplanar = true
		var s := mesh(ball(0.55), Vector3(k * 1.5 - 2.2, 2.2, -1), m)
		s.visible = false
		special.append(s)
	sun.rotation_degrees = Vector3(-50, 35, 0)
	add_child(sun)
	omni.position = Vector3(-1, 2.5, 1.5)
	omni.omni_range = 8
	omni.light_energy = 3
	add_child(omni)
	spot.position = Vector3(3, 4, 3)
	spot.spot_range = 12
	spot.spot_angle = 30
	spot.light_energy = 8
	add_child(spot)
	spot.look_at(Vector3(0, 0, -1))
	probe.size = Vector3(12, 6, 10)
	probe.position = Vector3(0, 2.5, 0)
	probe.update_mode = ReflectionProbe.UPDATE_ONCE
	add_child(probe)
	decal.size = Vector3(3, 2, 3)
	decal.texture_albedo = checks
	decal.position = Vector3(-2, 0, 2)
	add_child(decal)
	var move := ParticleProcessMaterial.new()
	move.direction = Vector3(0, 1, 0)
	move.initial_velocity_min = 2
	move.initial_velocity_max = 4
	move.spread = 25
	particles.process_material = move
	particles.draw_pass_1 = box(Vector3(0.08, 0.08, 0.08))
	particles.amount = 400
	particles.use_fixed_seed = true
	particles.seed = 5
	particles.position = Vector3(0, 0.5, 1)
	add_child(particles)
	world.environment = env
	add_child(world)
	var v := get_viewport()
	steps = [["sun", func(): sun.visible = true], ["omni_spot", func(): sun.visible = false; omni.visible = true; spot.visible = true],
		["ssao", func(): env.ssao_enabled = true; env.ssao_intensity = 4], ["ssil", func(): env.ssil_enabled = true; env.ssil_intensity = 3],
		["ssr", func(): env.ssr_enabled = true], ["sdfgi", func(): env.sdfgi_enabled = true; env.sdfgi_min_cell_size = 0.1], ["glow", func(): env.glow_enabled = true; env.glow_bloom = 0.3],
		["volumetric_fog", func(): env.volumetric_fog_enabled = true; env.volumetric_fog_density = 0.08], ["fog", func(): env.fog_enabled = true; env.fog_density = 0.08],
		["msaa4", func(): v.msaa_3d = Viewport.MSAA_4X], ["msaa8", func(): v.msaa_3d = Viewport.MSAA_8X], ["taa", func(): v.use_taa = true], ["fxaa", func(): v.screen_space_aa = Viewport.SCREEN_SPACE_AA_FXAA],
		["smaa", func(): v.screen_space_aa = 2], ["probe", func(): probe.visible = true], ["decal", func(): decal.visible = true], ["materials", func(): for s in special: s.visible = true],
		["fsr1", func(): v.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR; v.scaling_3d_scale = 0.67], ["fsr2", func(): v.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2; v.scaling_3d_scale = 0.67],
		["dof", func(): var a := CameraAttributesPractical.new(); a.dof_blur_far_enabled = true; a.dof_blur_far_distance = 6; a.dof_blur_near_enabled = true; a.dof_blur_near_distance = 5; cam.attributes = a],
		["particles", func(): particles.visible = true; particles.restart()], ["sky", func(): var s := Sky.new(); s.sky_material = PhysicalSkyMaterial.new(); env.sky = s; env.background_mode = Environment.BG_SKY; sun.visible = true],
		["agx", func(): env.tonemap_mode = 4; env.adjustment_enabled = true; env.adjustment_saturation = 1.3]]
	if OS.has_environment("ONLY"):
		var only := OS.get_environment("ONLY").split(",")
		steps = steps.filter(func(s): return s[0] in only)
	next()

func plain() -> void:
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.05, 0.06, 0.09)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.4, 0.45, 0.6)
	env.ambient_light_energy = 0.6
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	for p in ["ssao_enabled", "ssil_enabled", "ssr_enabled", "sdfgi_enabled", "glow_enabled", "volumetric_fog_enabled", "fog_enabled", "adjustment_enabled"]:
		env.set(p, false)
	var v := get_viewport()
	v.msaa_3d = Viewport.MSAA_DISABLED
	v.use_taa = false
	v.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
	v.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
	v.scaling_3d_scale = 1
	cam.attributes = null
	sun.visible = true
	sun.shadow_enabled = true
	omni.visible = false
	omni.shadow_enabled = true
	spot.visible = false
	spot.shadow_enabled = true
	probe.visible = false
	decal.visible = false
	particles.visible = false
	for s in special:
		s.visible = false

func next() -> void:
	at += 1
	frames = 0
	if at >= steps.size():
		print("all done")
		get_tree().quit()
		return
	plain()
	steps[at][1].call()

func _process(_d: float) -> void:
	frames += 1
	if at < steps.size() and frames == 40:
		await RenderingServer.frame_post_draw
		get_viewport().get_texture().get_image().save_png(OS.get_environment("SHOTS") + "/" + steps[at][0] + ".png")
		print("saved ", steps[at][0], " at ", Time.get_ticks_msec(), " ms")
		next()
