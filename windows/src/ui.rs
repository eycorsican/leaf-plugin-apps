//! The window: the conf on the left; on the right the controls, the plugin
//! downloads, the running leaf's plugin outbounds, the test and leaf's log.

use std::sync::Arc;
use std::time::{Duration, Instant};

use eframe::egui::{self, Color32, RichText};

use crate::lab::{self, Lab, OutboundState};
use crate::win;

/// What a click asks for, done once the state's lock is let go.
enum Action {
    LoadConf,
    SaveConf,
    Prefetch,
    CancelPrefetch,
    Start,
    Stop,
    ClearCache,
    Test,
    ClearLog,
    Relaunch,
}

struct LabApp {
    lab: Arc<Lab>,
    admin: bool,
    last_log: Instant,
}

pub fn run(lab: Arc<Lab>) -> eframe::Result {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("Leaf Plugin Lab")
            .with_inner_size([1180.0, 800.0])
            .with_min_inner_size([980.0, 640.0]),
        ..Default::default()
    };
    eframe::run_native(
        "Leaf Plugin Lab",
        options,
        Box::new(move |cc| {
            install_cjk_font(&cc.egui_ctx);
            let ctx = cc.egui_ctx.clone();
            lab.set_repaint(move || ctx.request_repaint());
            lab.refresh_log();
            Ok(Box::new(LabApp {
                lab,
                admin: win::is_admin(),
                last_log: Instant::now(),
            }))
        }),
    )
}

/// egui's own fonts have no CJK; the UI is in Chinese, so a system font
/// that has it is added behind them.
fn install_cjk_font(ctx: &egui::Context) {
    let fonts_dir = std::env::var_os("WINDIR")
        .map(|w| std::path::PathBuf::from(w).join("Fonts"))
        .unwrap_or_else(|| "C:\\Windows\\Fonts".into());
    let Some(data) = ["msyh.ttc", "msyh.ttf", "simsun.ttc", "simhei.ttf"]
        .iter()
        .find_map(|name| std::fs::read(fonts_dir.join(name)).ok())
    else {
        return;
    };
    let mut fonts = egui::FontDefinitions::default();
    fonts
        .font_data
        .insert("cjk".into(), Arc::new(egui::FontData::from_owned(data)));
    for family in [egui::FontFamily::Proportional, egui::FontFamily::Monospace] {
        fonts.families.entry(family).or_default().push("cjk".into());
    }
    ctx.set_fonts(fonts);
}

impl eframe::App for LabApp {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        if self.last_log.elapsed() >= Duration::from_secs(1) {
            self.lab.refresh_log();
            self.last_log = Instant::now();
        }
        ui.ctx().request_repaint_after(Duration::from_secs(1));

        let mut actions = vec![];
        {
            let mut s = self.lab.state();
            egui::Panel::left("conf")
                .resizable(true)
                .default_size(500.0)
                .min_size(380.0)
                .show(ui, |ui| conf_pane(ui, &mut s, &mut actions));
            egui::CentralPanel::default().show(ui, |ui| {
                egui::ScrollArea::vertical()
                    .id_salt("right")
                    .show(ui, |ui| {
                        controls(ui, &mut s, self.admin, &mut actions);
                        ui.separator();
                        plugins_pane(ui, &s, &self.lab);
                        ui.separator();
                        outbounds_pane(ui, &s);
                        ui.separator();
                        test_pane(ui, &mut s, &mut actions);
                        ui.separator();
                        log_pane(ui, &s, &mut actions);
                    });
            });
        }
        for action in actions {
            self.perform(action);
        }
    }

    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        self.lab.save_conf();
        if self.lab.is_running() {
            self.lab.stop();
            self.lab.wait_for_stop(Duration::from_secs(5));
        }
    }
}

impl LabApp {
    fn perform(&mut self, action: Action) {
        let lab = self.lab.clone();
        match action {
            Action::LoadConf => {
                std::thread::spawn(move || {
                    lab.fetch_conf();
                });
            }
            Action::SaveConf => {
                lab.save_conf();
                lab.state().status = "conf 已保存".into();
            }
            Action::Prefetch => {
                std::thread::spawn(move || {
                    lab.prefetch();
                });
            }
            Action::CancelPrefetch => lab.cancel_prefetch(),
            Action::Start => lab.start(),
            Action::Stop => {
                std::thread::spawn(move || lab.stop());
            }
            Action::ClearCache => lab.clear_cache(),
            Action::Test => {
                std::thread::spawn(move || {
                    lab.test();
                });
            }
            Action::ClearLog => lab.clear_log(),
            Action::Relaunch => {
                lab.save_conf();
                if win::relaunch_as_admin("") {
                    std::process::exit(0);
                }
                lab.state().status = "没有以管理员身份重新启动".into();
            }
        }
    }
}

fn conf_pane(ui: &mut egui::Ui, s: &mut lab::State, actions: &mut Vec<Action>) {
    ui.add_space(6.0);
    ui.horizontal(|ui| {
        if ui.button("从服务器加载").clicked() {
            actions.push(Action::LoadConf);
        }
        ui.add(
            egui::TextEdit::singleline(&mut s.conf_url)
                .hint_text("conf 地址")
                .desired_width(f32::INFINITY),
        );
    });
    ui.horizontal(|ui| {
        if ui.button("保存").clicked() {
            actions.push(Action::SaveConf);
        }
        ui.label(
            RichText::new("{LOG_FILE}、{NFAPI}、{NF_DRIVER} 在启动时替换")
                .small()
                .weak(),
        );
    });
    egui::ScrollArea::vertical().id_salt("conf").show(ui, |ui| {
        ui.add_sized(
            [ui.available_width(), ui.available_height().max(400.0)],
            egui::TextEdit::multiline(&mut s.conf)
                .font(egui::TextStyle::Monospace)
                .code_editor(),
        );
    });
}

fn controls(ui: &mut egui::Ui, s: &mut lab::State, admin: bool, actions: &mut Vec<Action>) {
    ui.add_space(4.0);
    ui.horizontal(|ui| {
        if s.prefetching {
            if ui.button("取消下载").clicked() {
                actions.push(Action::CancelPrefetch);
            }
        } else if ui
            .add_enabled(!s.running, egui::Button::new("下载插件"))
            .clicked()
        {
            actions.push(Action::Prefetch);
        }
        if s.running {
            if ui.button("停止 leaf").clicked() {
                actions.push(Action::Stop);
            }
        } else if ui
            .add_enabled(!s.prefetching, egui::Button::new("启动 leaf"))
            .clicked()
        {
            actions.push(Action::Start);
        }
        if ui
            .add_enabled(!s.running && !s.prefetching, egui::Button::new("清空缓存"))
            .clicked()
        {
            actions.push(Action::ClearCache);
        }
        ui.checkbox(&mut s.insecure, "跳过证书检查").on_hover_text(
            "PLUGIN_FETCH_INSECURE=1，以及 curl -k：仅此开发构建（plugin-fetch-insecure）有效",
        );
    });
    if !admin {
        ui.horizontal(|ui| {
            ui.label(
                RichText::new("没有管理员权限：nf 打不开驱动").color(Color32::from_rgb(200, 120, 0)),
            );
            if ui.button("以管理员身份重新启动").clicked() {
                actions.push(Action::Relaunch);
            }
        });
    }
    ui.label(&s.status);
}

fn plugins_pane(ui: &mut egui::Ui, s: &lab::State, lab: &Lab) {
    ui.horizontal(|ui| {
        ui.heading("插件");
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            ui.label(RichText::new(&s.overall).small().weak());
        });
    });
    if s.plugins.is_empty() {
        ui.label(
            RichText::new("点「下载插件」后在这里显示每个插件的进度")
                .small()
                .weak(),
        );
    }
    for row in &s.plugins {
        ui.horizontal(|ui| {
            ui.label(RichText::new(&row.name).strong());
            ui.label(&row.state);
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.label(
                    RichText::new(match row.total {
                        Some(total) if total > 0 => {
                            format!("{} / {}", lab::bytes(row.downloaded), lab::bytes(total))
                        }
                        _ => lab::bytes(row.downloaded),
                    })
                    .small()
                    .monospace(),
                );
            });
        });
        if let Some(progress) = row.progress() {
            ui.add(egui::ProgressBar::new(progress).desired_height(6.0));
        }
        if let Some(error) = &row.error {
            ui.label(RichText::new(error).small().color(Color32::RED));
        }
    }
    egui::CollapsingHeader::new(
        RichText::new(format!("缓存：{}", lab.cache_dir.display())).small(),
    )
    .id_salt("cache")
    .show(ui, |ui| {
        ui.label(RichText::new(&s.cache_listing).small().monospace());
    });
}

fn outbounds_pane(ui: &mut egui::Ui, s: &lab::State) {
    ui.heading("插件出站");
    if s.outbounds.is_empty() {
        ui.label(
            RichText::new(if s.running {
                "（conf 里没有插件出站）"
            } else {
                "leaf 运行时显示每个插件出站的状态"
            })
            .small()
            .weak(),
        );
    }
    for row in &s.outbounds {
        ui.horizontal(|ui| {
            let (text, color) = match row.state {
                OutboundState::Ready => ("就绪", Color32::from_rgb(0, 150, 60)),
                OutboundState::Loading => ("加载中", Color32::from_rgb(200, 120, 0)),
                OutboundState::Failed => ("失败", Color32::RED),
            };
            ui.label(RichText::new(&row.tag).strong());
            ui.label(RichText::new(text).color(color));
            if let Some(error) = &row.error {
                ui.label(RichText::new(error).small().weak());
            }
        });
    }
}

fn test_pane(ui: &mut egui::Ui, s: &mut lab::State, actions: &mut Vec<Action>) {
    ui.horizontal(|ui| {
        ui.heading("测试");
        if ui
            .add_enabled(s.running && !s.testing, egui::Button::new("发请求"))
            .clicked()
        {
            actions.push(Action::Test);
        }
        ui.checkbox(&mut s.via_socks, "经 SOCKS")
            .on_hover_text("不勾选时由 curl.exe 直接请求，nf 把它当作任何一个程序的流量接管");
        ui.add(
            egui::TextEdit::singleline(&mut s.test_url)
                .hint_text("经 leaf 访问的地址")
                .desired_width(f32::INFINITY),
        );
    });
    egui::ScrollArea::vertical()
        .id_salt("test")
        .max_height(110.0)
        .show(ui, |ui| {
            ui.add(
                egui::Label::new(RichText::new(&s.test_result).small().monospace()).selectable(true),
            );
        });
}

fn log_pane(ui: &mut egui::Ui, s: &lab::State, actions: &mut Vec<Action>) {
    ui.horizontal(|ui| {
        ui.heading("leaf 日志");
        if ui.button("清空").clicked() {
            actions.push(Action::ClearLog);
        }
    });
    egui::ScrollArea::both()
        .id_salt("log")
        .max_height(320.0)
        .stick_to_bottom(true)
        .show(ui, |ui| {
            ui.add(
                egui::Label::new(RichText::new(&s.log).size(10.0).monospace())
                    .selectable(true)
                    .wrap_mode(egui::TextWrapMode::Extend),
            );
        });
}
