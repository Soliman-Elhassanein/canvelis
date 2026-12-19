pub use canvas_model::shape::Mesh;

#[flutter_rust_bridge::frb(mirror(Mesh))]
pub struct _Mesh {
    pub vertices: Vec<f32>,
    pub indices: Vec<u32>,
    pub outline_points: Vec<f32>,
    pub outline_counts: Vec<u32>,
}
