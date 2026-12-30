extends Node3D
# 64 omni and 16 spot lights over a floor of small tiles with spheres and boxes: each tile is reached by few lights, so that the
# Mobile renderer (8 lights an object) can draw the same picture. Saves it and quits.
var frames := 0
func add_mesh(mesh: Mesh, at: Vector3, color: Color) -> void:
	var m := MeshInstance3D.new()
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = 0.6
	mesh.surface_set_material(0, mat)
	m.mesh = mesh
	m.position = at
	add_child(m)
func _ready() -> void:
	var cam := Camera3D.new()
	add_child(cam)
	cam.look_at_from_position(Vector3(0, 11, 13), Vector3(0, 0, 1.0))
	cam.fov = 60
	for x in range(-16, 16):
		for z in range(-16, 16):
			var p := PlaneMesh.new()
			p.size = Vector2(1, 1)
			add_mesh(p, Vector3(x + 0.5, 0, z + 0.5), Color(0.8, 0.8, 0.8))
	var omni := int(OS.get_environment('OMNI')) if OS.has_environment('OMNI') else 8
	var spots := int(OS.get_environment('SPOTS')) if OS.has_environment('SPOTS') else 16
	for i in range(omni):
		for k in range(omni):
			var l := OmniLight3D.new()
			l.position = Vector3(i * 2.6 - 9.1, 0.7, k * 2.6 - 9.1)
			l.light_color = Color.from_hsv(float((i * 3 + k * 5) % 16) / 16.0, 0.85, 1.0)
			l.light_energy = 2.0
			l.omni_range = 1.7
			l.shadow_enabled = (i + k) % 4 == 0 and OS.get_environment("SHADOWS") == "1"
			add_child(l)
			if (i + k) % 2 == 0:
				var s := SphereMesh.new()
				s.radius = 0.35
				s.height = 0.7
				add_mesh(s, Vector3(i * 2.6 - 8.2, 0.35, k * 2.6 - 9.1), Color(1, 1, 1))
	for i in range(spots):
		var s := SpotLight3D.new()
		s.position = Vector3((i % 4) * 5.2 - 7.8, 3.0, (i / 4) * 5.2 - 7.8)
		s.rotation_degrees = Vector3(-90, 0, 0)
		s.spot_range = 4.0
		s.spot_angle = 18
		s.light_energy = 3.0
		s.light_color = Color(1, 1, 0.9)
		add_child(s)
func _process(_d: float) -> void:
	frames += 1
	if frames % 10 == 0:
		print('frame ', frames)
	if frames == (int(OS.get_environment('FRAMES')) if OS.has_environment('FRAMES') else 90):
		var img := get_viewport().get_texture().get_image()
		img.save_png(OS.get_environment("SHOT"))
		print("fps ", Engine.get_frames_per_second(), " saved")
		get_tree().quit()
