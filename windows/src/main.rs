//! The Windows plugin lab: fetches a conf from the dev server, runs leaf on
//! it with the nf inbound (the NetFilter SDK driver, which captures this
//! machine's traffic) and the plugins it names, and sends a request through
//! it. See leaf-plugin-apps/README.md.

#![windows_subsystem = "windows"]

mod lab;
mod selftest;
mod ui;
mod win;

fn main() {
    let lab = lab::Lab::new();
    if let Some(code) = selftest::run_if_asked(&lab) {
        std::process::exit(code);
    }
    if let Err(e) = ui::run(lab) {
        eprintln!("{}", e);
        std::process::exit(1);
    }
}
