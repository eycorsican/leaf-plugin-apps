//! Compiles the C SOCKS5 plugin into the app, as leaf-ffi does for its
//! `plugin-socks5-c` feature: with `LEAF_PLUGIN_STATIC_NAME`, which renames
//! its descriptor function to `leaf_plugin_socks5_c_get_descriptor` and stops
//! it being exported. main.rs registers it as the builtin `socks5-c`.

fn main() {
    let source = "../../leaf-plugins/socks5-cabi-c/socks5.c";
    println!("cargo:rerun-if-changed={}", source);
    println!("cargo:rerun-if-changed=../../leaf-plugin-abi/include/leaf_plugin_abi.h");
    let mut build = cc::Build::new();
    build
        .file(source)
        .include("../../leaf-plugin-abi/include")
        .define("LEAF_PLUGIN_STATIC_NAME", "socks5_c")
        .warnings(true);
    if !build.get_compiler().is_like_msvc() {
        build.flag("-std=c11");
    }
    build.compile("leaf_plugin_socks5_c");
}
