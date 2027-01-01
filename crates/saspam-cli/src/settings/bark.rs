use super::*;
use crate::{ask_yes, interactive::pause_result};
use saspam_protocol::bark::Bark;

fn load(cfg: &toml::Value) -> Result<Bark, String> {
    match cfg.get("bark") {
        Some(value) => value
            .clone()
            .try_into()
            .map_err(|_| "Invalid [bark] settings".into()),
        None => Ok(Bark::default()),
    }
}

fn set_fields(b: &mut Bark, fields: [bool; 3]) {
    b.include_ip = Some(fields[0]);
    b.include_user = Some(fields[1]);
    b.include_server = Some(fields[2]);
    b.include_connection = fields.iter().all(|v| *v);
}

pub(super) fn summary(cfg: &toml::Value) -> Result<(), String> {
    let b = load(cfg)?;
    let [ip, user, server] = b.visibility(get_bool(cfg, "mobile", "required"));
    println!(
        "Bark enabled: {} (devices: {}, IP: {}, SSH user: {}, server: {})",
        b.enabled,
        b.keys().len(),
        ip,
        user,
        server
    );
    Ok(())
}

fn request(command: PamCommand) -> Result<(), String> {
    let mut stream = UnixStream::connect(PAM_SOCKET).map_err(|e| e.to_string())?;
    stream
        .set_read_timeout(Some(Duration::from_secs(15)))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(Duration::from_secs(3)))
        .map_err(|e| e.to_string())?;
    serde_json::to_writer(&mut stream, &command).map_err(|e| e.to_string())?;
    stream.write_all(b"\n").map_err(|e| e.to_string())?;
    let mut line = String::new();
    BufReader::new(stream)
        .read_line(&mut line)
        .map_err(|e| e.to_string())?;
    let reply: Reply = serde_json::from_str(&line).map_err(|e| e.to_string())?;
    if reply.ok {
        Ok(())
    } else {
        Err(reply.error.unwrap_or_else(|| "Bark error".into()))
    }
}

fn merge(cfg: &mut toml::Value, b: &Bark) -> Result<(), String> {
    if !b.valid() {
        return Err("BarkのHTTPS URLと通知先（有効時は1〜8台）を確認してください / Check HTTPS URL and devices".into());
    }
    let value = toml::Value::try_from(b).map_err(|_| "Invalid Bark settings")?;
    let table = cfg
        .as_table_mut()
        .ok_or("Invalid config")?
        .entry("bark")
        .or_insert_with(|| toml::Value::Table(Default::default()));
    table
        .as_table_mut()
        .ok_or("Invalid [bark]")?
        .extend(value.as_table().ok_or("Invalid Bark settings")?.clone());
    Ok(())
}

fn save(original: &str, cfg: &toml::Value, b: &Bark) -> Result<String, String> {
    root()?;
    let mut next = cfg.clone();
    merge(&mut next, b)?;
    let text = toml::to_string_pretty(&next).map_err(|_| "Cannot serialize configuration")?;
    let lock = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open("/run/lock/saspam-updater-singleton.lock")
        .map_err(|e| e.to_string())?;
    lock.try_lock()
        .map_err(|_| "Update or approval change in progress")?;
    if fs::read_to_string(CFG).map_err(|e| e.to_string())? != original {
        return Err("設定ファイルが変更されました。開き直してください / Reopen settings after concurrent changes".into());
    }
    let active = service_active("saspamd") || Path::new(PAM_SOCKET).exists();
    write_private(Path::new(CFG), &text)?;
    if active && request(PamCommand::ReloadBark { version: VERSION }).is_err() {
        write_private(Path::new(CFG), original)?;
        request(PamCommand::ReloadBark{version:VERSION})
            .map_err(|_| "設定ファイルを復元しました。デーモンの状態を確認してください / File restored, check daemon")?;
        return Err("設定を復元しました / Bark changes rolled back".into());
    }
    Ok(text)
}

fn masked(b: &Bark) -> Vec<String> {
    b.keys()
        .iter()
        .enumerate()
        .map(|(i, key)| {
            let name = b
                .device_names
                .get(i)
                .filter(|n| !n.is_empty() && !n.chars().any(char::is_control))
                .cloned()
                .unwrap_or_else(|| format!("Device {}", i + 1));
            let tail = if key.len() >= 8 && key.is_ascii() && !key.chars().any(char::is_control) {
                &key[key.len() - 4..]
            } else {
                ""
            };
            format!("{name}  ••••{tail}")
        })
        .collect()
}

fn edit(b: &mut Bark, index: usize, value: Option<(String, String)>) -> Result<(), String> {
    let mut keys: Vec<String> = b.keys().into_iter().map(str::to_owned).collect();
    let mut names = b.device_names.clone();
    names.resize(keys.len(), String::new());
    if index > keys.len() {
        return Err("Unknown device".into());
    }
    if let Some((name, key)) = value {
        if name.chars().count() > 40 || name.chars().any(char::is_control) {
            return Err("端末名は40文字以内です / Invalid device name".into());
        }
        if keys
            .iter()
            .enumerate()
            .any(|(n, k)| n != index && *k == key)
        {
            return Err("登録済みのキーです / Duplicate device key".into());
        }
        if index == keys.len() {
            if index >= 8 {
                return Err("最大8台です / Maximum 8 devices".into());
            }
            keys.push(key);
            names.push(name);
        } else {
            keys[index] = key;
            names[index] = name;
        }
    } else {
        if index >= keys.len() {
            return Err("Unknown device".into());
        }
        keys.remove(index);
        names.remove(index);
        if keys.is_empty() {
            b.enabled = false;
        }
    }
    b.device_names = names;
    b.device_key = keys.first().cloned().unwrap_or_default();
    b.device_keys = keys.into_iter().skip(1).collect();
    Ok(())
}

fn read_key(lang: &str) -> Result<String, String> {
    let key = crate::interactive::secret_prompt(t(
        lang,
        "Barkデバイスキー（非表示）: ",
        "Bark device key (hidden): ",
    ))
    .map_err(|e| e.to_string())?;
    if !(8..=256).contains(&key.len())
        || key.contains(['/', '?', '#', '"'])
        || key.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(t(
            lang,
            "URLではなくデバイスキーだけを入力してください",
            "Enter only the device key",
        )
        .into());
    }
    Ok(key)
}

pub(super) fn legacy(original: &str, cfg: &toml::Value, values: &[String]) -> Result<(), String> {
    if values.len() != 1 {
        return Err("Usage: saspam config set bark on|off|key".into());
    }
    let mut b = load(cfg)?;
    match values[0].as_str() {
        "on" => b.enabled = true,
        "off" => b.enabled = false,
        "key" => {
            let key = read_key(&current_language())?;
            if b.device_key.is_empty() && !b.keys().is_empty() {
                b.device_names.insert(0, String::new());
            }
            b.device_key = key;
        }
        _ => return Err("Usage: saspam config set bark on|off|key".into()),
    }
    save(original, cfg, &b)?;
    Ok(())
}

pub fn menu() -> Result<(), String> {
    root()?;
    let lang = current_language();
    let l = lang.as_str();
    let mut original = fs::read_to_string(CFG).map_err(|e| e.to_string())?;
    let cfg: toml::Value = toml::from_str(&original).map_err(|_| "Invalid config")?;
    let mut b = load(&cfg)?;
    let mobile = get_bool(&cfg, "mobile", "required");
    if b.keys().is_empty()
        && !b.include_connection
        && b.include_ip.is_none()
        && b.include_user.is_none()
        && b.include_server.is_none()
    {
        set_fields(&mut b, [false; 3]);
    }
    let mut dirty = false;
    let mut selected = 0;
    loop {
        let fields = b.visibility(mobile);
        let on = |x| if x { "ON" } else { "OFF" };
        let labels = masked(&b);
        let endpoint = if Bark::valid_server(&b.server) {
            b.server.clone()
        } else {
            "Invalid URL".to_owned()
        };
        let entries = vec![
            format!("{}  {}", t(l, "通知", "Notifications"), on(b.enabled)),
            format!(
                "{}  {}/8",
                t(l, "端末一覧・変更・削除", "Manage devices"),
                labels.len()
            ),
            t(l, "端末を追加", "Add device").into(),
            format!("{}  {}", t(l, "接続元IP", "Source IP"), on(fields[0])),
            format!(
                "{}  {}",
                t(l, "ログイン先ユーザー", "SSH user"),
                on(fields[1])
            ),
            format!("{}  {}", t(l, "サーバー名", "Server name"), on(fields[2])),
            format!("{}  {}", t(l, "配信先", "Endpoint"), endpoint),
            t(l, "保存して反映", "Save and apply").into(),
            t(
                l,
                "テスト通知（全端末・個別）",
                "Test notification (all or one)",
            )
            .into(),
            t(l, "戻る", "Back").into(),
        ];
        let title = format!(
            "{}{}",
            t(l, "Bark通知設定", "Bark settings"),
            if dirty {
                t(l, " · 未保存", " · Unsaved")
            } else {
                ""
            }
        );
        let i = choose(&title, &entries, selected, l)?.unwrap_or(9);
        selected = i;
        if i == 9 {
            if !dirty
                || !std::io::IsTerminal::is_terminal(&std::io::stdin())
                || ask_yes(t(
                    l,
                    "変更を破棄して戻りますか？",
                    "Discard unsaved changes?",
                ))?
            {
                return Ok(());
            }
            continue;
        }
        let result = (|| -> Result<(), String> {
            match i {
                0 => {
                    if !b.enabled && labels.is_empty() {
                        return Err(t(l, "先に端末を追加してください", "Add a device first").into());
                    }
                    b.enabled = !b.enabled;
                }
                1 => {
                    if labels.is_empty() {
                        return Err(t(l, "未登録です", "No devices").into());
                    }
                    let Some(n) = choose(t(l, "通知先端末", "Devices"), &labels, 0, l)? else {
                        return Ok(());
                    };
                    let commands = [
                        t(l, "名前を変更", "Rename"),
                        t(l, "キーを交換", "Replace key"),
                        t(l, "削除", "Remove"),
                        t(l, "戻る", "Back"),
                    ]
                    .map(str::to_owned);
                    let Some(op) = choose(&labels[n], &commands, 0, l)? else {
                        return Ok(());
                    };
                    let mut name = b.device_names.get(n).cloned().unwrap_or_default();
                    let mut key = b.keys()[n].to_owned();
                    match op {
                        0 => name = ask(t(l, "端末名", "Device name"), &name)?,
                        1 => key = read_key(l)?,
                        2 => {
                            let warning = if labels.len() == 1 {
                                t(
                                    l,
                                    "最後の端末です。削除して通知をOFFにしますか？",
                                    "Remove last device and disable alerts?",
                                )
                            } else {
                                t(l, "この通知先を削除しますか？", "Remove this recipient?")
                            };
                            if !ask_yes(&format!("{}  {warning}", labels[n]))? {
                                return Ok(());
                            }
                        }
                        _ => return Ok(()),
                    }
                    edit(&mut b, n, if op == 2 { None } else { Some((name, key)) })?;
                }
                2 => {
                    if labels.len() >= 8 {
                        return Err(t(l, "最大8台です", "Maximum 8 devices").into());
                    }
                    let name = ask(
                        t(l, "端末名", "Device name"),
                        &format!("Device {}", labels.len() + 1),
                    )?;
                    edit(&mut b, labels.len(), Some((name, read_key(l)?)))?;
                }
                3..=5 => {
                    let mut flags = fields;
                    flags[i - 3] = !flags[i - 3];
                    set_fields(&mut b, flags);
                }
                6 => {
                    let url = ask(t(l, "BarkサーバーのHTTPS URL", "Bark HTTPS URL"), &endpoint)?
                        .trim_end_matches('/')
                        .to_owned();
                    if !Bark::valid_server(&url) {
                        return Err("Invalid HTTPS URL".into());
                    }
                    if url != b.server
                        && !ask_yes(t(
                            l,
                            "この配信先にデバイスキーと通知内容を送ります。変更しますか？",
                            "Send device keys and messages to this server?",
                        ))?
                    {
                        return Ok(());
                    }
                    b.server = url;
                }
                7 => {
                    if !dirty {
                        return Ok(());
                    }
                    if b.enabled && fields.contains(&true) && !ask_yes(t(l,
                        "ONの接続情報はBarkサーバーに送信され、ロック画面に表示される場合があります。保存しますか？",
                        "Enabled details go to the Bark server and may appear on the lock screen. Save?"))? {return Ok(());}
                    original = save(&original, &cfg, &b)?;
                    dirty = false;
                    println!("{}", t(l, "Bark設定を保存しました", "Bark settings saved"));
                    return pause_result(l);
                }
                8 => {
                    if dirty || !b.enabled {
                        return Err(t(
                            l,
                            "通知をONにして先に保存してください",
                            "Enable and save first",
                        )
                        .into());
                    }
                    let mut targets = vec![t(l, "全端末", "All devices").to_owned()];
                    targets.extend(labels);
                    let Some(n) = choose(t(l, "テスト送信先", "Test recipient"), &targets, 0, l)?
                    else {
                        return Ok(());
                    };
                    request(if n == 0 {
                        PamCommand::NotificationTest {
                            version: VERSION,
                            provider: "bark".into(),
                        }
                    } else {
                        PamCommand::BarkTest {
                            version: VERSION,
                            index: n - 1,
                        }
                    })?;
                    println!(
                        "{}",
                        t(
                            l,
                            "送信しました。端末で受信を確認してください",
                            "Submitted. Check your device."
                        )
                    );
                    return pause_result(l);
                }
                _ => return Ok(()),
            }
            dirty = true;
            Ok(())
        })();
        if let Err(err) = result {
            eprintln!("{err}");
            pause_result(l)?;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn device_management_preserves_legacy_recipients_and_other_settings() {
        let mut cfg: toml::Value = toml::from_str(
            r#"
[general]
server_name="host"
[bark]
enabled=true
device_key="first-key-1000"
device_keys=["first-key-1000","other-key-2000"]
include_connection=true
extra="keep"
"#,
        )
        .unwrap();
        let mut b = load(&cfg).unwrap();
        assert_eq!(b.keys().len(), 2);
        assert_eq!(b.visibility(true), [true; 3]);
        assert!(!masked(&b).join(" ").contains("first-key"));
        assert!(!format!("{b:?}").contains("other-key"));
        assert!(edit(
            &mut b,
            2,
            Some(("duplicate".into(), "other-key-2000".into()))
        )
        .is_err());
        edit(&mut b, 1, Some(("Backup".into(), "new-key-3000".into()))).unwrap();
        edit(&mut b, 0, None).unwrap();
        assert_eq!(b.keys(), ["new-key-3000"]);
        assert_eq!(b.device_names, ["Backup"]);
        set_fields(&mut b, [true, false, true]);
        merge(&mut cfg, &b).unwrap();
        assert_eq!(cfg["bark"]["extra"].as_str(), Some("keep"));
        assert_eq!(cfg["general"]["server_name"].as_str(), Some("host"));
        assert_eq!(load(&cfg).unwrap().visibility(false), [true, false, true]);
        edit(&mut b, 0, None).unwrap();
        assert!(!b.enabled && b.keys().is_empty());
    }

    #[test]
    fn limit_and_server_validation() {
        let mut b = Bark::default();
        for i in 0..8 {
            edit(
                &mut b,
                i,
                Some((format!("phone{i}"), format!("test-key-{i}"))),
            )
            .unwrap();
        }
        assert!(edit(&mut b, 8, Some(("ninth".into(), "test-key-9".into()))).is_err());
        assert!(b.valid());
        for invalid in [
            "http://example.org",
            "https://user:pass@example.org",
            "https://host/?key=a",
            "https://host#x",
            "https://",
        ] {
            assert!(!Bark::valid_server(invalid));
        }
        assert!(Bark::valid_server("https://push.example.org:8443/bark"));
    }
}
