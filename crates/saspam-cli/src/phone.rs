use super::{ask_yes, interactive::{choose, pause_result, t}, settings, root};
use std::{fs, process::Command};

fn run(cmd: &mut Command) -> Result<(), String> {
    if cmd.status().map_err(|e| e.to_string())?.success() { Ok(()) }
    else { Err("iPhone setup interrupted / 操作は完了しませんでした".into()) }
}

fn setup(action: &str, lang: &str) -> Result<(), String> {
    let mut cmd = Command::new("/usr/bin/python3");
    cmd.args(["-I", "-c", include_str!("phone_admin.py"), action, lang]);
    if action == "direct" {
        cmd.arg(serde_json::json!({"tls":include_str!("direct_tls.py"),"renew":include_str!("renew_tls.py")}).to_string());
    }
    if action == "install" {
        if super::mobile_required() || super::service_active("saspam-mobile-verifier") {
            return Err(t(lang, "稼働中のサービスを保護するため、再導入前にDiscordへ切り替えてください。", "Switch to Discord before reinstalling active services.").into());
        }
        // Keep the existing updater archive allowlist. Bundle known inputs at compile time.
        macro_rules! bundle {
            ($($path:literal),*) => {
                serde_json::json!({$($path: include_str!(concat!("../../../", $path))),*})
            }
        }
        let files = bundle!("scripts/install-mobile-from-build.sh",
            "integrations/mobile/gateway.py", "integrations/mobile/verifier.py",
            "integrations/mobile/requirements.txt", "integrations/mobile/security-key.html",
            "integrations/mobile/security-key.js", "systemd/saspam-mobile-gateway.service",
            "systemd/saspam-mobile-verifier.service");
        cmd.arg(files.to_string());
    }
    run(&mut cmd)
}

pub fn registry(action: &str) -> Result<(), String> {
    root()?;
    if !super::mobile_required() || !super::service_active("saspam-mobile-verifier") {
        return Err("先に初期セットアップを実行してください / Run initial setup first".into());
    }
    let env = fs::read_to_string("/etc/saspam/mobile.env").map_err(|e| e.to_string())?;
    let rp = env.lines().filter_map(|s| s.trim().strip_prefix("SASPAM_RP_ID=")).collect::<Vec<_>>();
    if rp.len() != 1 || rp[0].is_empty() { return Err("Check SASPAM_RP_ID".into()); }
    let user = std::env::var("SUDO_USER").unwrap_or_else(|_| "root".into());
    run(Command::new("/usr/sbin/runuser").args(["-u","saspam-verify","--",
        "/opt/saspam/mobile-venv/bin/python","-I","-c",include_str!("phone_pair.py"),
        action,&settings::current_language(),rp[0],&user]))
}

pub fn select(lang: &str, first: bool) -> Result<(), String> {
    let current = settings::current_method()?;
    let mut options = vec![
        ("iphone", "iPhone + YubiKey"),
        ("both", t(lang, "ハイブリッド · Discord と iPhone 両方必須", "Hybrid · require Discord AND iPhone")),
        ("either", t(lang, "ハイブリッド · Discord または iPhone", "Hybrid · Discord OR iPhone")),
    ];
    if !first {
        options.push(("iphone-2", t(lang, "iPhone + YubiKey（2人承認）", "iPhone + YubiKey (two approvers)")));
        options.push(("discord", "Discord"));
    }
    let labels = options.iter().map(|(_, label)| label.to_string()).collect::<Vec<_>>();
    let title = format!("{} · {}", t(lang, "SSHの承認方法", "SSH approval method"), current);
    let Some(index) = choose(&title, &labels, options.iter().position(|x| x.0 == current).unwrap_or(0), lang)? else { return Ok(()); };
    let method = options[index].0;
    if current == method { return Ok(()); }
    let mut args = vec![method.to_owned(), "--ack-recovery".into()];
    if method == "either" {
        if !ask_yes(t(lang, "Discordのみでもログイン可能です。許可しますか？", "Discord alone will allow login. Continue?"))? { return Ok(()); }
        args.push("--ack-either".into());
    }
    if !ask_yes(t(lang, "変更中は新規SSHが拒否される場合があります。既存接続と復旧コンソールを確保し、切替テストを開始しますか？",
        "New logins may be interrupted. Keep the session and recovery console open. Start trial?"))? {return Ok(());}
    if first || (current == "discord" && method != "discord" && method != "iphone-2" &&
        ask_yes(t(lang, "この画面でQRを発行しますか？", "Issue a QR code now?"))?) {
        args.push("--wizard".into());
    }
    settings::config_change("approval", &args, true)
}

fn wizard(lang: &str) -> Result<(), String> {
    if super::mobile_required() { return registry("pair"); }
    setup("install",lang)?;
    if !std::path::Path::new("/etc/systemd/system/saspam-mobile-gateway.service.d/70-saspam-direct.conf").exists() &&
        (!std::path::Path::new("/etc/saspam/mobile.env").exists() ||
        ask_yes(t(lang, "Tailscale・HTTPSを設定しますか？", "Configure Tailscale and HTTPS?"))?) {
        if ask_yes(t(lang, "Serveを使わずにTailscale IPで直接HTTPSを設定しますか？", "Use direct HTTPS on the Tailscale IP instead of Serve?"))? {
            setup("direct",lang)?;
        } else {
            setup("tailscale",lang)?;
        }
    }
    select(lang,true)
}

pub fn menu() -> Result<(),String> {
    root()?;
    let lang = settings::current_language();
    let labels = [
        ("初期セットアップ・端末登録", "Initial setup and pairing"),
        ("追加サービスのインストール", "Install mobile services"),
        ("Tailscale・HTTPS設定", "Configure Tailscale and HTTPS"),
        ("招待QR・JSONを発行", "Pair via QR or JSON"),
        ("SSHの承認方法", "SSH approval method"),
        ("登録端末・YubiKey一覧", "Devices and security keys"),
        ("端末を失効", "Revoke device"),
        ("YubiKeyを失効", "Revoke security key"),
        ("承認テスト", "Test approval"),
        ("Bark通知設定・テスト", "Bark settings and test"),
        ("Tailscale IPで直接HTTPS・切替", "Toggle direct HTTPS on Tailscale IP"),
        ("iPhone接続診断", "Check iPhone connectivity"),
        ("戻る", "Back"),
    ].map(|(ja,en)| t(&lang,ja,en).to_owned());
    let mut selected = 0;
    loop {
        let title = format!("{} · {}", t(&lang,"iPhone連携管理","iPhone management"), settings::current_method()?);
        let Some(i) = choose(&title,&labels,selected,&lang)? else { return Ok(()); };
        selected = i;
        let result = match i {
            0 => wizard(&lang),
            1 => setup("install",&lang),
            2 => setup("tailscale",&lang),
            3 if !super::mobile_required() => select(&lang,true),
            3 => registry("pair"),
            4 => select(&lang,false),
            5 => registry("keys"),
            6 => registry("revoke"),
            7 => registry("revoke-key"),
            8 => super::test_login(),
            9 => settings::notify_menu(),
            10 => setup("direct",&lang),
            11 => setup("diagnose",&lang),
            _ => return Ok(()),
        };
        if let Err(err) = result { eprintln!("{err}"); }
        pause_result(&lang)?;
    }
}
