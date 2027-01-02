//! Versioned newline-delimited JSON over local UNIX sockets.
//! No PAM credentials or SSH private key material ever cross this boundary.
use serde::{Deserialize, Serialize};
pub mod bark;

pub const VERSION: u8 = 2;
pub const PAM_SOCKET: &str = "/run/saspam/pam.sock";
pub const BOT_SOCKET: &str = "/run/saspam/bot.sock";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum PamCommand {
    Authorize { version: u8, user: String, service: String, remote_host: String, #[serde(default)] auth_methods: Vec<AuthMethod> },
    Probe { version: u8 },
    CheckIdle { version: u8 },
    NotificationTest { version: u8, provider: String },
    ReloadBark { version: u8 },
    BarkTest { version: u8, index: usize },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum BotCommand {
    List { version: u8 },
    Get { version: u8, request_id: String },
    Decide { version: u8, request_id: String, decision: Decision, actor_id: String, guild_id: String, channel_id: String, role_ids: Vec<String> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Decision { Approve, Deny }

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthMethod { PublicKey, Fido, FidoEcdsaSk, FidoEd25519Sk, Password, KeyboardInteractive, Hostbased, Unknown }

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status { Pending, Approved, Denied, Expired }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingRequest {
    pub request_id: String,
    pub user: String,
    pub service: String,
    #[serde(default)]
    pub auth_methods: Vec<AuthMethod>,
    pub remote_host: String,
    pub server_name: String,
    pub created_unix: u64,
    pub expires_unix: u64,
    pub status: Status,
    pub actor_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_approver: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Reply {
    pub ok: bool,
    #[serde(default, skip_serializing_if="Option::is_none")]
    pub status: Option<Status>,
    #[serde(default, skip_serializing_if="Option::is_none")]
    pub requests: Option<Vec<PendingRequest>>,
    #[serde(default, skip_serializing_if="Option::is_none")]
    pub error: Option<String>,
}
impl Reply {
    pub fn ok() -> Self { Self { ok:true, status: None, requests:None, error:None } }
    pub fn denied(reason: &str) -> Self { Self { ok:false, status:None, requests:None, error:Some(reason.to_string()) } }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn discord_role_decision_roundtrip() {
        let value = BotCommand::Decide {
            version: VERSION, request_id: "00000000-0000-0000-0000-000000000000".into(),
            decision: Decision::Approve, actor_id: "123456789012345678".into(),
            guild_id: "111111111111111111".into(), channel_id: "222222222222222222".into(),
            role_ids: vec!["333333333333333333".into(), "444444444444444444".into()]
        };
        let data = serde_json::to_string(&value).unwrap();
        assert!(matches!(serde_json::from_str::<BotCommand>(&data).unwrap(), BotCommand::Decide { role_ids, .. } if role_ids.len() == 2));
    }
    #[test]
    fn notification_test_is_versioned() {
        let cmd = PamCommand::NotificationTest { version: VERSION, provider: "ntfy".into() };
        let body = serde_json::to_string(&cmd).unwrap();
        assert!(matches!(serde_json::from_str::<PamCommand>(&body).unwrap(), PamCommand::NotificationTest { version, provider } if version == VERSION && provider == "ntfy"));
    }
    #[test]
    fn missing_optional_method_metadata_is_compatible() {
        let body = r#"{"action":"authorize","version":2,"user":"ubuntu","service":"sshd","remote_host":"192.0.2.9"}"#;
        assert!(matches!(serde_json::from_str::<PamCommand>(body).unwrap(), PamCommand::Authorize { auth_methods, .. } if auth_methods.is_empty()));
    }
    #[test]
    fn json_protocol_roundtrip() {
        let value = PamCommand::Authorize { version: VERSION, user:"ubuntu".into(), service:"sshd".into(), remote_host:"192.0.2.50".into(), auth_methods: vec![AuthMethod::PublicKey] };
        let json = serde_json::to_string(&value).unwrap();
        assert!(json.contains("\"action\":\"authorize\""));
        assert!(matches!(serde_json::from_str::<PamCommand>(&json).unwrap(), PamCommand::Authorize{version,..} if version == VERSION));
    }
}
