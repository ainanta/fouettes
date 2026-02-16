fn main() {
    println!("fouettes {}", env!("CARGO_PKG_VERSION"));
    println!(
        "boundaries: {}",
        fouettes_proto::boundary_names().join(", ")
    );
}
