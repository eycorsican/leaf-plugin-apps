//! What the lab does: keeps the conf, downloads the plugins it names, runs
//! leaf on it with the nf inbound, and sends a request through leaf. Every
//! operation here blocks; the window runs them on threads of their own, the
//! self-test in order on its one.

use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use leaf::app::outbound::plugin::PluginOutboundState;
use leaf::app::outbound::plugin_fetch::{self, FetchError, FetchEventKind, FetchOptions};

use crate::win;

pub const RUNTIME_ID: u16 = 1;

// leaf-ffi's error codes, so that the lab reports what the other labs do.
pub const ERR_OK: i32 = 0;
pub const ERR_CONFIG: i32 = 2;
pub const ERR_IO: i32 = 3;
pub const ERR_RUNTIME: i32 = 7;
pub const ERR_PLUGIN_FETCH: i32 = 10;
pub const ERR_CANCELLED: i32 = 11;

/// One plugin of a prefetch, as its events left it.
#[derive(Clone, Default)]
pub struct PluginRow {
    pub name: String,
    pub state: String,
    pub downloaded: u64,
    pub total: Option<u64>,
    pub error: Option<String>,
}

impl PluginRow {
    pub fn progress(&self) -> Option<f32> {
        self.total
            .filter(|t| *t > 0)
            .map(|t| self.downloaded as f32 / t as f32)
    }
}

/// A plugin outbound of the running leaf.
#[derive(Clone)]
pub struct OutboundRow {
    pub tag: String,
    pub state: OutboundState,
    pub error: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum OutboundState {
    Ready,
    Loading,
    Failed,
}

/// What the window shows and edits.
pub struct State {
    pub conf: String,
    pub conf_url: String,
    pub test_url: String,
    pub insecure: bool,
    /// Send the test request to leaf's SOCKS inbound rather than let nf
    /// capture it.
    pub via_socks: bool,
    pub plugins: Vec<PluginRow>,
    pub overall: String,
    pub status: String,
    pub running: bool,
    pub prefetching: bool,
    pub testing: bool,
    pub test_result: String,
    pub log: String,
    pub cache_listing: String,
    pub outbounds: Vec<OutboundRow>,
    pub last_exit: i32,
}

#[derive(serde::Serialize, serde::Deserialize)]
struct Settings {
    conf_url: String,
    test_url: String,
    insecure: bool,
    via_socks: bool,
}

pub struct Lab {
    state: Mutex<State>,
    pub support_dir: PathBuf,
    pub cache_dir: PathBuf,
    pub log_file: PathBuf,
    conf_file: PathBuf,
    settings_file: PathBuf,
    /// nfapi.dll, which build.sh puts beside the executable.
    pub nfapi: PathBuf,
    cancel_prefetch: AtomicBool,
    repaint: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
}

/// Where build.sh points the lab by default: the dev server on manage.
const DEFAULT_CONF_URL: &str = match option_env!("LAB_CONF_URL") {
    Some(url) => url,
    None => "https://127.0.0.1:8443/windows.conf",
};
const DEFAULT_TEST_URL: &str = match option_env!("LAB_TEST_URL") {
    Some(url) => url,
    None => "http://127.0.0.1:8080/",
};
/// The NetFilter driver's name, which {NF_DRIVER} in a conf becomes: build.sh
/// takes it from NF_DRIVER or from the SDK's driver file. Empty leaves
/// {NF_DRIVER} as it is, for the conf to name the driver itself.
const NF_DRIVER: &str = match option_env!("LAB_NF_DRIVER") {
    Some(name) => name,
    None => "",
};

impl Lab {
    pub fn new() -> Arc<Lab> {
        let base = std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let support_dir = base.join("LeafPluginLab");
        let cache_dir = support_dir.join("plugin-cache");
        let _ = fs::create_dir_all(&cache_dir);
        let conf_file = support_dir.join("lab.conf");
        let settings_file = support_dir.join("settings.json");
        let settings: Option<Settings> = fs::read(&settings_file)
            .ok()
            .and_then(|data| serde_json::from_slice(&data).ok());
        let nfapi = std::env::current_exe()
            .ok()
            .and_then(|exe| exe.parent().map(|dir| dir.join("nfapi.dll")))
            .unwrap_or_else(|| PathBuf::from("nfapi.dll"));
        let state = State {
            conf: fs::read_to_string(&conf_file).unwrap_or_else(|_| PLACEHOLDER_CONF.to_string()),
            conf_url: settings
                .as_ref()
                .map_or(DEFAULT_CONF_URL.to_string(), |s| s.conf_url.clone()),
            test_url: settings
                .as_ref()
                .map_or(DEFAULT_TEST_URL.to_string(), |s| s.test_url.clone()),
            insecure: settings.as_ref().map_or(true, |s| s.insecure),
            via_socks: settings.as_ref().map_or(false, |s| s.via_socks),
            plugins: vec![],
            overall: String::new(),
            status: if win::is_admin() {
                "空闲".into()
            } else {
                "空闲。没有管理员权限：nf 起不来，只能经 SOCKS 测试（conf 里去掉 nf 一行）".into()
            },
            running: false,
            prefetching: false,
            testing: false,
            test_result: String::new(),
            log: String::new(),
            cache_listing: String::new(),
            outbounds: vec![],
            last_exit: 0,
        };
        let lab = Arc::new(Lab {
            state: Mutex::new(state),
            log_file: support_dir.join("leaf.log"),
            support_dir,
            cache_dir,
            conf_file,
            settings_file,
            nfapi,
            cancel_prefetch: AtomicBool::new(false),
            repaint: Mutex::new(None),
        });
        lab.refresh_cache();
        lab
    }

    pub fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn set_repaint(&self, f: impl Fn() + Send + Sync + 'static) {
        *self.repaint.lock().unwrap() = Some(Box::new(f));
    }

    fn repaint(&self) {
        if let Some(f) = self.repaint.lock().unwrap().as_ref() {
            f();
        }
    }

    fn set_status(&self, status: impl Into<String>) {
        self.state().status = status.into();
        self.repaint();
    }

    pub fn status(&self) -> String {
        self.state().status.clone()
    }

    pub fn is_running(&self) -> bool {
        self.state().running
    }

    // MARK: conf

    pub fn save_conf(&self) {
        let s = self.state();
        let _ = fs::create_dir_all(&self.support_dir);
        let _ = fs::write(&self.conf_file, &s.conf);
        let settings = Settings {
            conf_url: s.conf_url.clone(),
            test_url: s.test_url.clone(),
            insecure: s.insecure,
            via_socks: s.via_socks,
        };
        if let Ok(data) = serde_json::to_vec_pretty(&settings) {
            let _ = fs::write(&self.settings_file, data);
        }
    }

    /// The conf as leaf gets it: {LOG_FILE} becomes the file the log view
    /// shows, {NFAPI} the nfapi.dll beside the executable, {NF_DRIVER} the
    /// driver's name the app was built with.
    fn effective_conf(&self) -> String {
        let conf = self
            .state()
            .conf
            .replace("{LOG_FILE}", &self.log_file.to_string_lossy())
            .replace("{NFAPI}", &self.nfapi.to_string_lossy());
        if NF_DRIVER.is_empty() {
            conf
        } else {
            conf.replace("{NF_DRIVER}", NF_DRIVER)
        }
    }

    /// Fetches the conf the dev server rendered, with its plugins' current
    /// sha256 and size. curl.exe, which comes with Windows, does the request.
    pub fn fetch_conf(&self) -> bool {
        let (url, insecure) = {
            let s = self.state();
            (s.conf_url.trim().to_string(), s.insecure)
        };
        if url.is_empty() {
            self.set_status("conf 地址无效");
            return false;
        }
        self.set_status(format!("正在从 {} 加载 conf…", url));
        let mut args = vec!["-sS", "-f", "-L", "--max-time", "20"];
        if insecure {
            args.push("-k");
        }
        args.push(&url);
        match win::run_hidden("curl.exe", &args) {
            Ok(out) if out.status.success() => {
                let Ok(text) = String::from_utf8(out.stdout) else {
                    self.set_status("加载 conf 失败：不是 UTF-8");
                    return false;
                };
                self.state().conf = text.replace("\r\n", "\n");
                self.save_conf();
                self.set_status("已从服务器加载 conf");
                true
            }
            Ok(out) => {
                let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
                self.set_status(format!("加载 conf 失败：{}", err));
                false
            }
            Err(e) => {
                self.set_status(format!("加载 conf 失败：{}", e));
                false
            }
        }
    }

    // MARK: environment

    /// What leaf reads from the environment when it downloads: where the
    /// cache is, and -- in this development build only -- whether to check
    /// the server's certificate.
    fn apply_environment(&self) {
        let insecure = self.state().insecure;
        std::env::set_var("PLUGIN_CACHE_DIR", &self.cache_dir);
        std::env::set_var("PLUGIN_FETCH_INSECURE", if insecure { "1" } else { "0" });
    }

    // MARK: prefetch

    /// Downloads what the conf names and the cache lacks; returns leaf's code.
    pub fn prefetch(&self) -> i32 {
        {
            let mut s = self.state();
            if s.prefetching {
                return -1;
            }
            s.prefetching = true;
            s.plugins.clear();
            s.overall.clear();
            s.status = "正在下载插件…".into();
        }
        self.save_conf();
        self.apply_environment();
        self.cancel_prefetch.store(false, Ordering::SeqCst);
        register_builtin_plugins();
        let code = self.run_prefetch(&self.effective_conf());
        {
            let mut s = self.state();
            s.prefetching = false;
            s.status = format!("下载结束：{}", describe(code));
        }
        self.refresh_cache();
        self.repaint();
        code
    }

    fn run_prefetch(&self, conf: &str) -> i32 {
        let config = match leaf::config::from_string(conf) {
            Ok(config) => config,
            Err(e) => {
                self.set_status(format!("conf 错误：{}", e));
                return ERR_CONFIG;
            }
        };
        let options = match FetchOptions::from_env() {
            Ok(options) => options,
            Err(e) => {
                return match plugin_fetch::has_url_plugins(&config) {
                    Ok(false) => ERR_OK,
                    _ => {
                        self.set_status(format!("conf 错误：{}", e));
                        ERR_CONFIG
                    }
                }
            }
        };
        let mut on_event = |event: &plugin_fetch::FetchEvent<'_>| -> bool {
            self.apply_event(event);
            !self.cancel_prefetch.load(Ordering::SeqCst)
        };
        match plugin_fetch::prefetch(&config, &options, &mut on_event) {
            Ok(()) => ERR_OK,
            Err(FetchError::Config(_)) => ERR_CONFIG,
            Err(FetchError::Failed(_)) => ERR_PLUGIN_FETCH,
            Err(FetchError::Cancelled) => ERR_CANCELLED,
        }
    }

    pub fn cancel_prefetch(&self) {
        self.cancel_prefetch.store(true, Ordering::SeqCst);
        self.set_status("正在取消…");
    }

    fn apply_event(&self, event: &plugin_fetch::FetchEvent<'_>) {
        let mut s = self.state();
        while s.plugins.len() < event.count {
            s.plugins.push(PluginRow::default());
        }
        if let Some(row) = s.plugins.get_mut(event.index) {
            row.name = event.plugin.to_string();
            row.downloaded = event.downloaded;
            row.total = event.total;
            row.state = match event.kind {
                FetchEventKind::Queued => "排队",
                FetchEventKind::Cached => "已在缓存",
                FetchEventKind::Started => "开始",
                FetchEventKind::Progress => "下载中",
                FetchEventKind::Done => "完成",
                FetchEventKind::Failed => "失败",
            }
            .to_string();
            if event.kind == FetchEventKind::Failed {
                row.error = event.error.map(str::to_string);
            }
        }
        s.overall = match event.all_total {
            Some(total) if total > 0 => {
                format!("共 {} / {}", bytes(event.all_downloaded), bytes(total))
            }
            _ => format!("共 {}", bytes(event.all_downloaded)),
        };
        drop(s);
        self.repaint();
    }

    // MARK: run

    /// Starts leaf on a thread of its own and returns at once; `running`
    /// says when it has stopped.
    pub fn start(self: &Arc<Self>) {
        {
            let mut s = self.state();
            if s.running {
                return;
            }
            s.running = true;
            s.outbounds.clear();
            s.status = "leaf 启动中（缺的插件会在启动时下载）…".into();
        }
        self.save_conf();
        self.apply_environment();
        let _ = fs::write(&self.log_file, b"");
        register_builtin_plugins();
        let conf = self.effective_conf();
        let uses_nf = conf_uses_nf(&conf);
        let lab = self.clone();
        std::thread::spawn(move || {
            // Blocks until leaf stops; returns at once on a failed start.
            let result = leaf::start(
                RUNTIME_ID,
                leaf::StartOptions {
                    config: leaf::Config::Str(conf),
                    runtime_opt: leaf::RuntimeOption::SingleThread,
                },
            );
            let code = match &result {
                Ok(()) => ERR_OK,
                Err(e) => error_code(e),
            };
            // Names nf answered with fake IPs stay in Windows' DNS cache, where
            // they lead nowhere once leaf is gone.
            if uses_nf {
                let _ = win::run_hidden("ipconfig.exe", &["/flushdns"]);
            }
            {
                let mut s = lab.state();
                s.running = false;
                s.last_exit = code;
                s.outbounds.clear();
                s.status = match result {
                    Ok(()) => "leaf 已停止".into(),
                    Err(e) => format!("leaf 启动失败：{}（{}），详见日志", describe(code), e),
                };
            }
            lab.refresh_cache();
            lab.repaint();
        });
        let lab = self.clone();
        std::thread::spawn(move || {
            if lab.wait_for_socks(Duration::from_secs(15)) && lab.is_running() {
                let port = lab.socks_port();
                lab.set_status(if uses_nf {
                    format!("leaf 运行中：nf 接管本机流量；SOCKS 127.0.0.1:{}", port)
                } else {
                    format!("leaf 运行中，SOCKS 127.0.0.1:{}（conf 里没有 nf）", port)
                });
            }
            while lab.is_running() {
                lab.refresh_outbounds();
                std::thread::sleep(Duration::from_secs(1));
            }
        });
    }

    pub fn stop(&self) {
        leaf::shutdown(RUNTIME_ID);
    }

    /// Whether leaf's SOCKS inbound accepts a connection within `timeout`,
    /// giving up early if leaf stops.
    pub fn wait_for_socks(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if !self.is_running() {
                return false;
            }
            if can_connect(self.socks_port()) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        false
    }

    pub fn wait_for_stop(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        while self.is_running() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(100));
        }
        !self.is_running()
    }

    /// Reads the states of the running leaf's plugin outbounds.
    pub fn refresh_outbounds(&self) {
        let manager = leaf::RUNTIME_MANAGER
            .lock()
            .unwrap()
            .get(&RUNTIME_ID)
            .cloned();
        let Some(manager) = manager else { return };
        let rows = manager
            .blocking_plugin_outbound_states()
            .into_iter()
            .map(|(tag, state)| match state {
                PluginOutboundState::Ready => OutboundRow {
                    tag,
                    state: OutboundState::Ready,
                    error: None,
                },
                PluginOutboundState::Loading { last_error } => OutboundRow {
                    tag,
                    state: OutboundState::Loading,
                    error: last_error,
                },
                PluginOutboundState::Failed(reason) => OutboundRow {
                    tag,
                    state: OutboundState::Failed,
                    error: Some(reason),
                },
            })
            .collect();
        self.state().outbounds = rows;
        self.repaint();
    }

    // MARK: test

    /// The conf's socks-port, which leaf's SOCKS inbound listens on.
    pub fn socks_port(&self) -> u16 {
        socks_port(&self.state().conf).unwrap_or(1086)
    }

    /// Fetches the test url with curl.exe: a process of its own, which nf
    /// captures as it would any other app's (leaf's own process is the
    /// local proxy, whose connections nf leaves alone), or, with `via_socks`,
    /// through leaf's SOCKS inbound. True for HTTP 200 from the test page
    /// that does not say the request came straight from this machine.
    pub fn test(&self) -> bool {
        let (url, via_socks, insecure) = {
            let mut s = self.state();
            s.testing = true;
            (s.test_url.trim().to_string(), s.via_socks, s.insecure)
        };
        self.save_conf();
        let port = self.socks_port();
        let path = if via_socks {
            format!("经 SOCKS 127.0.0.1:{}", port)
        } else {
            "经 nf".to_string()
        };
        self.state().test_result = format!("请求中：{}（{}）", url, path);
        self.repaint();
        let socks = format!("127.0.0.1:{}", port);
        let mut args = vec![
            "-sS",
            "--max-time",
            "15",
            "-o",
            "-",
            "-w",
            "\n__LAB_HTTP_CODE__%{http_code}",
        ];
        if insecure {
            args.push("-k");
        }
        if via_socks {
            args.push("--socks5-hostname");
            args.push(&socks);
        }
        args.push(&url);
        let began = Instant::now();
        let output = win::run_hidden("curl.exe", &args);
        let ms = began.elapsed().as_millis();
        let (ok, result) = match output {
            Ok(out) => {
                let text = String::from_utf8_lossy(&out.stdout).to_string();
                let (body, code) = match text.rsplit_once("\n__LAB_HTTP_CODE__") {
                    Some((body, code)) => (body.to_string(), code.trim().parse::<u16>().unwrap_or(0)),
                    None => (text.clone(), 0),
                };
                if code == 0 {
                    let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
                    (false, format!("请求失败（{}，{} ms）：{}", path, ms, err))
                } else {
                    let direct = body.contains("directly, from");
                    let preview: String = body.chars().take(2048).collect();
                    let note = if direct { "\n\n注意：测试页说请求没有经过代理" } else { "" };
                    (
                        code == 200 && !direct,
                        format!(
                            "HTTP {}，{} 字节，{} ms（{}）{}\n\n{}",
                            code,
                            body.len(),
                            ms,
                            path,
                            note,
                            preview
                        ),
                    )
                }
            }
            Err(e) => (false, format!("运行 curl.exe 失败：{}", e)),
        };
        {
            let mut s = self.state();
            s.testing = false;
            s.test_result = result;
        }
        self.repaint();
        ok
    }

    pub fn test_result(&self) -> String {
        self.state().test_result.clone()
    }

    // MARK: cache and log

    pub fn clear_cache(&self) {
        let _ = fs::remove_dir_all(&self.cache_dir);
        let _ = fs::create_dir_all(&self.cache_dir);
        self.refresh_cache();
        self.set_status("缓存已清空");
    }

    pub fn refresh_cache(&self) {
        let mut lines = vec![];
        let mut digests: Vec<_> = fs::read_dir(&self.cache_dir)
            .map(|dir| dir.flatten().collect())
            .unwrap_or_default();
        digests.sort_by_key(|e| e.file_name());
        for digest in digests {
            let name = digest.file_name().to_string_lossy().to_string();
            let short: String = name.chars().take(12).collect();
            for file in fs::read_dir(digest.path()).into_iter().flatten().flatten() {
                let size = file.metadata().map(|m| m.len()).unwrap_or(0);
                lines.push(format!(
                    "{}…/{}  {}",
                    short,
                    file.file_name().to_string_lossy(),
                    bytes(size)
                ));
            }
        }
        self.state().cache_listing = if lines.is_empty() {
            "（空）".into()
        } else {
            lines.join("\n")
        };
    }

    /// The last 64 KiB of leaf's log, without terminal colours.
    pub fn refresh_log(&self) {
        let text = read_tail(&self.log_file, 64 * 1024).unwrap_or_default();
        let text = strip_ansi(&text);
        let mut s = self.state();
        if s.log != text {
            s.log = text;
        }
    }

    pub fn clear_log(&self) {
        let _ = fs::write(&self.log_file, b"");
        self.refresh_log();
    }
}

/// Registers the plugins linked into the app as builtins, once.
pub fn register_builtin_plugins() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        // Safety: socks5.c, compiled by build.rs, whose descriptor function
        // is the one it exports when built as a library of its own.
        if let Err(e) = unsafe {
            leaf::app::outbound::plugin::register_builtin_plugin(
                "socks5-c",
                leaf_plugin_socks5_c_get_descriptor,
            )
        } {
            eprintln!("registering builtin plugin [socks5-c] failed: {}", e);
        }
    });
}

extern "C" {
    fn leaf_plugin_socks5_c_get_descriptor() -> *const leaf::app::outbound::plugin::PluginDescriptor;
}

fn error_code(e: &leaf::Error) -> i32 {
    match e {
        leaf::Error::Config(..) => ERR_CONFIG,
        leaf::Error::Io(..) => ERR_IO,
        leaf::Error::PluginFetch(..) => ERR_PLUGIN_FETCH,
        leaf::Error::Cancelled => ERR_CANCELLED,
        _ => ERR_RUNTIME,
    }
}

pub fn describe(code: i32) -> String {
    match code {
        0 => "成功 (ERR_OK)".into(),
        1 => "conf 路径错误".into(),
        2 => "conf 错误 (ERR_CONFIG)".into(),
        3 => "IO 错误".into(),
        7 => "运行时错误".into(),
        10 => "有插件下载失败 (ERR_PLUGIN_FETCH)".into(),
        11 => "已取消 (ERR_CANCELLED)".into(),
        12 => "此构建不支持 (ERR_UNSUPPORTED)".into(),
        _ => format!("错误码 {}", code),
    }
}

pub fn bytes(n: u64) -> String {
    const UNITS: [&str; 4] = ["KB", "MB", "GB", "TB"];
    if n < 1000 {
        return format!("{} 字节", n);
    }
    let mut value = n as f64;
    let mut unit = "";
    for u in UNITS {
        value /= 1000.0;
        unit = u;
        if value < 1000.0 {
            break;
        }
    }
    format!("{:.1} {}", value, unit)
}

/// The conf's `socks-port` in [General].
pub fn socks_port(conf: &str) -> Option<u16> {
    general_value(conf, "socks-port").and_then(|v| v.parse().ok())
}

/// Whether the conf has an nf inbound: `nf = ...` in [General].
pub fn conf_uses_nf(conf: &str) -> bool {
    general_value(conf, "nf").is_some()
}

fn general_value(conf: &str, key: &str) -> Option<String> {
    let mut in_general = false;
    for line in conf.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            in_general = line.eq_ignore_ascii_case("[General]");
            continue;
        }
        if !in_general || line.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = line.split_once('=') {
            if k.trim() == key {
                return Some(v.trim().to_string());
            }
        }
    }
    None
}

pub fn can_connect(port: u16) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    TcpStream::connect_timeout(&addr, Duration::from_millis(300)).is_ok()
}

fn read_tail(path: &Path, max: u64) -> std::io::Result<String> {
    let mut file = fs::File::open(path)?;
    let size = file.metadata()?.len();
    file.seek(SeekFrom::Start(size.saturating_sub(max)))?;
    let mut data = vec![];
    file.read_to_end(&mut data)?;
    Ok(String::from_utf8_lossy(&data).replace("\r\n", "\n"))
}

/// Drops ANSI escape sequences (`ESC [ ... letter`), which are for terminals.
fn strip_ansi(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' && chars.peek() == Some(&'[') {
            chars.next();
            for c in chars.by_ref() {
                if c.is_ascii_alphabetic() {
                    break;
                }
            }
        } else {
            out.push(c);
        }
    }
    out
}

pub const PLACEHOLDER_CONF: &str = "\
# 点「从服务器加载」获取 dev server 渲染好的 conf（windows.conf），
# 或者直接在这里编辑。{LOG_FILE} 会被替换成日志视图显示的文件，
# {NFAPI} 会被替换成程序旁边的 nfapi.dll，{NF_DRIVER} 会被替换成
# 构建时给的驱动名（build.sh 的 NF_DRIVER，或 SDK 里的驱动文件名）。

[General]
loglevel = debug
logoutput = {LOG_FILE}
socks-interface = 127.0.0.1
socks-port = 1086
# NetFilter SDK 的驱动名和 nfapi.dll；需要管理员权限。
nf = {NF_DRIVER}, {NFAPI}
always-fake-ip = *
";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_general_values() {
        let conf = "[General]\nsocks-port = 1999\nnf = {NF_DRIVER}, {NFAPI}\n[Proxy]\nsocks-port = 1\n";
        assert_eq!(socks_port(conf), Some(1999));
        assert!(conf_uses_nf(conf));
        assert!(!conf_uses_nf("[General]\n# nf = {NF_DRIVER}\n"));
    }

    #[test]
    fn strips_colours() {
        assert_eq!(strip_ansi("\u{1b}[2mfoo\u{1b}[0m bar"), "foo bar");
    }
}
