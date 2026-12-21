@tool
extends EditorPlugin


func _enter_tree() -> void:
	add_custom_type("CameraReprojection", "Node", preload("camera_reprojection.gd"),
			EditorInterface.get_base_control().get_theme_icon("Camera3D", "EditorIcons"))


func _exit_tree() -> void:
	remove_custom_type("CameraReprojection")
