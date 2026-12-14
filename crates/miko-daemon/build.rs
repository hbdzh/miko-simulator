// SPDX-License-Identifier: Apache-2.0
fn main() {
    println!("cargo:rerun-if-changed=native/ocr.m");
    cc::Build::new()
        .file("native/ocr.m")
        .flag("-fobjc-arc")
        .compile("miko_ocr");
    for framework in ["Vision", "Foundation"] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
    println!("cargo:rustc-link-lib=objc");
}
