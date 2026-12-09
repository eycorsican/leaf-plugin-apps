//! `LeafPluginLab.exe --selftest [conf url [test url]] [--only A,B]
//! [--repeat n] [--also-url url] [--via nf|socks]`: what a person does in
//! the window, in order, printing each step and exiting 0 if every one
//! worked. Loads the conf from the dev server, empties the cache, downloads
//! the plugins, then for each proxy and chain starts leaf with FINAL set to
//! it, waits for its plugin outbounds to be ready, fetches the test url and
//! stops it.
//!
//! `--via nf` (the default) lets nf capture the test request, as it would
//! any app's, and needs the lab to run elevated; the test page then has to
//! say the request came through the proxy. `--via socks` takes the nf line
//! out of the conf and sends the request to leaf's SOCKS inbound, which
//! needs no elevation.
//!
//! The lines also go to selftest.log in the lab's data directory: an
//! elevated run has no console of its starter's to print to.

use std::fs::File;
use std::io::Write;
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::lab::{self, Lab, OutboundState};

struct Options {
    conf_url: Option<String>,
    test_url: Option<String>,
    only: Vec<String>,
    repeat: usize,
    also_url: Option<String>,
    via_socks: bool,
}

fn parse(args: &[String]) -> Option<Options> {
    let flag = args.iter().position(|a| a == "--selftest")?;
    let positional: Vec<&String> = args[flag + 1..]
        .iter()
        .take_while(|a| !a.starts_with("--"))
        .collect();
    let option = |name: &str| -> Option<String> {
        let i = args.iter().position(|a| a == name)?;
        args.get(i + 1).cloned()
    };
    Some(Options {
        conf_url: positional.first().map(|s| s.to_string()),
        test_url: positional.get(1).map(|s| s.to_string()),
        only: option("--only")
            .unwrap_or_default()
            .split(',')
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect(),
        repeat: option("--repeat")
            .and_then(|n| n.parse().ok())
            .unwrap_or(1)
            .max(1),
        also_url: option("--also-url"),
        via_socks: option("--via").as_deref() == Some("socks"),
    })
}

struct Out(Option<File>);

impl Out {
    fn line(&mut self, text: &str) {
        println!("{}", text);
        let _ = std::io::stdout().flush();
        if let Some(file) = self.0.as_mut() {
            let _ = writeln!(file, "{}", text);
        }
    }

    fn step(&mut self, name: &str, ok: bool, detail: &str) -> bool {
        self.line(&format!(
            "{} {}: {}",
            if ok { "ok  " } else { "FAIL" },
            name,
            detail.replace('\n', " ")
        ));
        ok
    }
}

/// Runs the self-test if the command line asks for it, and returns its exit
/// code; None to open the window.
pub fn run_if_asked(lab: &Arc<Lab>) -> Option<i32> {
    let args: Vec<String> = std::env::args().collect();
    let options = parse(&args)?;
    crate::win::attach_parent_console();
    let mut out = Out(File::create(lab.support_dir.join("selftest.log")).ok());

    // Starting leaf saves the conf; a test's conf, urls and port are not the
    // window's, so what was saved is put back afterwards.
    let saved = {
        let s = lab.state();
        (s.conf.clone(), s.conf_url.clone(), s.test_url.clone(), s.via_socks)
    };
    {
        let mut s = lab.state();
        if let Some(url) = &options.conf_url {
            s.conf_url = url.clone();
        }
        if let Some(url) = &options.test_url {
            s.test_url = url.clone();
        }
        s.via_socks = options.via_socks;
    }
    let ok = run(lab, &options, &mut out);
    {
        let mut s = lab.state();
        (s.conf, s.conf_url, s.test_url, s.via_socks) = saved;
    }
    lab.save_conf();
    out.line(if ok { "SELFTEST PASSED" } else { "SELFTEST FAILED" });
    Some(if ok { 0 } else { 1 })
}

fn run(lab: &Arc<Lab>, options: &Options, out: &mut Out) -> bool {
    let mut ok = true;
    if !options.via_socks
        && !out.step(
            "elevated",
            crate::win::is_admin(),
            "nf needs the lab to run as administrator; or use --via socks",
        )
    {
        return false;
    }
    if !out.step("load conf", lab.fetch_conf(), &lab.status()) {
        return false;
    }
    if options.via_socks {
        let conf = without_nf(&lab.state().conf);
        lab.state().conf = conf;
    } else if !lab::conf_uses_nf(&lab.state().conf) {
        return out.step("nf in conf", false, "the conf has no `nf =` line");
    }
    lab.clear_cache();
    let code = lab.prefetch();
    let rows: Vec<String> = lab
        .state()
        .plugins
        .iter()
        .map(|r| format!("{}={}", r.name, r.state))
        .collect();
    ok &= out.step(
        "prefetch",
        code == 0,
        &format!("{}; {}", lab::describe(code), rows.join(" ")),
    );

    // Something else on the conf's SOCKS port, such as the lab's own window,
    // would answer the requests and pass or fail them for its own reasons.
    let port = lab.socks_port();
    if lab::can_connect(port) {
        if let Some(free) = free_port() {
            out.line(&format!(
                "note: something already listens on SOCKS port {}; using {}",
                port, free
            ));
            let conf = with_socks_port(&lab.state().conf, free);
            lab.state().conf = conf;
        }
    }

    let original = lab.state().conf.clone();
    let chosen: Vec<String> = proxies(&original)
        .into_iter()
        .filter(|p| options.only.is_empty() || options.only.contains(p))
        .collect();
    ok &= out.step("proxies", !chosen.is_empty(), &chosen.join(", "));
    for proxy in &chosen {
        lab.state().conf = with_final(&original, proxy);
        lab.start();
        let up = lab.wait_for_socks(Duration::from_secs(20));
        if !out.step(&format!("start {}", proxy), up, &lab.status()) {
            ok = false;
            lab.stop();
            lab.wait_for_stop(Duration::from_secs(10));
            continue;
        }
        ok &= wait_for_outbounds(lab, proxy, out);
        if options.repeat == 1 && options.also_url.is_none() {
            let fetched = lab.test();
            ok &= out.step(&format!("test via {}", proxy), fetched, &lab.test_result());
        } else {
            ok &= fetch_repeatedly(lab, proxy, options, out);
        }
        lab.stop();
        ok &= out.step(
            &format!("stop {}", proxy),
            lab.wait_for_stop(Duration::from_secs(10)),
            &lab.status(),
        );
    }
    lab.state().conf = original;
    ok
}

/// Waits for the plugin outbounds leaf loads in the background to be
/// ready; true when none failed.
fn wait_for_outbounds(lab: &Lab, proxy: &str, out: &mut Out) -> bool {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        lab.refresh_outbounds();
        let rows = lab.state().outbounds.clone();
        let loading = rows.iter().any(|r| r.state == OutboundState::Loading);
        if !loading || Instant::now() > deadline {
            let failed: Vec<String> = rows
                .iter()
                .filter(|r| r.state != OutboundState::Ready)
                .map(|r| format!("{}: {}", r.tag, r.error.clone().unwrap_or_default()))
                .collect();
            return out.step(
                &format!("plugin outbounds for {}", proxy),
                failed.is_empty(),
                &if failed.is_empty() {
                    format!("{} ready", rows.len())
                } else {
                    failed.join("; ")
                },
            );
        }
        std::thread::sleep(Duration::from_millis(250));
    }
}

/// `--repeat` rounds of the test url, and `--also-url` with each; a line
/// per failure.
fn fetch_repeatedly(lab: &Lab, proxy: &str, options: &Options, out: &mut Out) -> bool {
    let test_url = lab.state().test_url.clone();
    let mut urls = vec![test_url.clone()];
    urls.extend(options.also_url.clone());
    let mut passed = vec![0; urls.len()];
    let mut millis = vec![0u128; urls.len()];
    for round in 1..=options.repeat {
        for (i, url) in urls.iter().enumerate() {
            lab.state().test_url = url.clone();
            let began = Instant::now();
            let fetched = lab.test();
            millis[i] += began.elapsed().as_millis();
            if fetched {
                passed[i] += 1;
            } else {
                out.step(
                    &format!("test via {} #{} {}", proxy, round, url),
                    false,
                    &lab.test_result(),
                );
            }
        }
    }
    lab.state().test_url = test_url.clone();
    let mut ok = true;
    for (i, url) in urls.iter().enumerate() {
        let which = if *url == test_url { "test page" } else { url };
        ok &= out.step(
            &format!("test via {} x{} {}", proxy, options.repeat, which),
            passed[i] == options.repeat,
            &format!(
                "{}/{} ok, avg {} ms",
                passed[i],
                options.repeat,
                millis[i] / options.repeat as u128
            ),
        );
    }
    ok
}

fn free_port() -> Option<u16> {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").ok()?;
    listener.local_addr().ok().map(|a| a.port())
}

/// What the test goes through: each proxy and group of the conf, except the
/// layers a chain is made of (a transport such as ShadowTLS cannot carry
/// traffic on its own) and the groups that only pick among others.
pub fn proxies(conf: &str) -> Vec<String> {
    let mut section = String::new();
    let mut proxies = vec![];
    let mut chains = vec![];
    let mut layers = std::collections::HashSet::new();
    for line in conf.lines().map(str::trim) {
        if line.starts_with('[') {
            section = line.to_lowercase();
            continue;
        }
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((name, rest)) = line.split_once('=') else {
            continue;
        };
        let name = name.trim().to_string();
        let fields: Vec<&str> = rest.split(',').map(str::trim).collect();
        if section == "[proxy]" {
            proxies.push(name);
        } else if section == "[proxy group]" && fields.first() == Some(&"chain") {
            chains.push(name);
            layers.extend(fields[1..].iter().map(|s| s.to_string()));
        }
    }
    proxies.retain(|p| !layers.contains(p));
    proxies.extend(chains);
    proxies
}

pub fn with_final(conf: &str, proxy: &str) -> String {
    map_lines(conf, |line| {
        line.trim()
            .starts_with("FINAL")
            .then(|| format!("FINAL, {}", proxy))
    })
}

fn with_socks_port(conf: &str, port: u16) -> String {
    map_lines(conf, |line| {
        let (key, _) = line.split_once('=')?;
        (key.trim() == "socks-port").then(|| format!("socks-port = {}", port))
    })
}

/// The conf without its nf inbound, for a run that needs no elevation.
fn without_nf(conf: &str) -> String {
    map_lines(conf, |line| {
        let (key, _) = line.split_once('=')?;
        (key.trim() == "nf").then(|| format!("# {}", line.trim()))
    })
}

fn map_lines(conf: &str, f: impl Fn(&str) -> Option<String>) -> String {
    conf.split('\n')
        .map(|line| f(line).unwrap_or_else(|| line.to_string()))
        .collect::<Vec<_>>()
        .join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    const CONF: &str = "[General]\nsocks-port = 1086\nnf = {NF_DRIVER}, {NFAPI}\n\
        [Proxy]\nSS = ss, x, 1\nLayer = plugin, plugin=shadowtls\nInner = ss, x, 2\n\
        [Proxy Group]\nChain = chain, Layer, Inner\nPick = failover, SS, Chain\n\
        [Rule]\nFINAL, SS\n";

    #[test]
    fn lists_what_can_carry_traffic() {
        assert_eq!(proxies(CONF), vec!["SS", "Chain"]);
    }

    #[test]
    fn rewrites_lines() {
        assert!(with_final(CONF, "Chain").contains("\nFINAL, Chain\n"));
        assert!(with_socks_port(CONF, 2000).contains("\nsocks-port = 2000\n"));
        let conf = without_nf(CONF);
        assert!(conf.contains("\n# nf = {NF_DRIVER}, {NFAPI}\n"));
        assert!(!lab::conf_uses_nf(&conf));
    }
}
