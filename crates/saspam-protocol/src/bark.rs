//! Shared Bark configuration. Recipient order is stable across CLI and daemon.
use serde::{Deserialize, Serialize};

#[derive(Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct Bark {
    pub enabled: bool,
    pub server: String,
    pub device_key: String,
    pub device_keys: Vec<String>,
    pub device_names: Vec<String>,
    pub include_connection: bool,
    pub include_ip: Option<bool>,
    pub include_user: Option<bool>,
    pub include_server: Option<bool>,
}

impl Default for Bark {
    fn default() -> Self {
        Self {
            enabled: false,
            server: "https://api.day.app".into(),
            device_key: String::new(),
            device_keys: Vec::new(),
            device_names: Vec::new(),
            include_connection: false,
            include_ip: None,
            include_user: None,
            include_server: None,
        }
    }
}

impl std::fmt::Debug for Bark {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Bark")
            .field("enabled", &self.enabled)
            .field("devices", &self.keys().len())
            .finish_non_exhaustive()
    }
}

impl Bark {
    pub fn keys(&self) -> Vec<&str> {
        let mut result = Vec::new();
        for key in std::iter::once(&self.device_key).chain(self.device_keys.iter()) {
            if !key.is_empty() && !result.contains(&key.as_str()) {
                result.push(key.as_str());
            }
        }
        result
    }

    pub fn visibility(&self, mobile: bool) -> [bool; 3] {
        // Before beta.3, Discord-only messages always included all fields.
        let legacy = !mobile || self.include_connection;
        [self.include_ip, self.include_user, self.include_server].map(|v| v.unwrap_or(legacy))
    }

    pub fn valid_server(value: &str) -> bool {
        !value
            .chars()
            .any(|ch| ch.is_control() || ch.is_whitespace())
            && !value.contains(['@', '?', '#', '\\'])
            && value.starts_with("https://")
            && url::Url::parse(value).is_ok_and(|u| {
                u.has_host()
                    && u.username().is_empty()
                    && u.password().is_none()
                    && u.query().is_none()
                    && u.fragment().is_none()
            })
    }

    pub fn valid(&self) -> bool {
        let keys = self.keys();
        Self::valid_server(&self.server)
            && keys.len() <= 8
            && (!self.enabled || !keys.is_empty())
            && keys.iter().all(|key| {
                key.len() <= 256 && !key.chars().any(|ch| ch.is_whitespace() || ch.is_control())
            })
    }
}
