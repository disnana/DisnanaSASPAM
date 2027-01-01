use super::{peer_uid, read_frame, status_reply, unix_now, Decision, Reply, State, Status};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{io, sync::Arc, time::Duration};
use tokio::{io::AsyncWriteExt, net::UnixStream, time::timeout};

pub const SOCKET: &str = "/run/saspam/mobile.sock";
const VERIFIER_SOCKET: &str = "/run/saspam-verifier/verify.sock";
const IPC_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct Config {
    pub required: bool,
    pub hybrid: String,
    pub approvers: u8,
}

impl Default for Config {
    fn default() -> Self {
        Self { hybrid: "off".into(), required: false, approvers: 1 }
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
enum Command {
    Enroll { body: Value },
    Deny { request_id: String, proof: Value },
    Pending { pair_id: String, token: String },
    Approve { request_id: String, proof: Value },
}

async fn verify(uid: u32, command: Value) -> io::Result<Value> {
    timeout(IPC_TIMEOUT, async {
        let mut stream = UnixStream::connect(VERIFIER_SOCKET).await?;
        if peer_uid(&stream)? != uid {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "unexpected verifier UID"));
        }
        let mut bytes = serde_json::to_vec(&command)?;
        bytes.push(b'\n');
        stream.write_all(&bytes).await?;
        let result: Value = serde_json::from_slice(&read_frame(&mut stream).await?)?;
        if result["ok"] != true {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "mobile verification rejected"));
        }
        Ok(result)
    })
    .await
    .map_err(io::Error::other)?
}

async fn dispatch(state: &State, uid: u32, command: Command) -> Result<Value, ()> {
    let deny = matches!(&command, Command::Deny { .. });
    match command {
        Command::Enroll { body } => {
            verify(uid, json!({"action": "enroll", "body": body})).await.map_err(|_| ())
        }
        Command::Pending { pair_id, token } => {
            let pending = state.mobile_pending().await;
            let pending_ids: Vec<_> = pending.iter().map(|r| &r.request_id).collect();
            let allowed = verify(uid, json!({"action": "view", "pair_id": pair_id, "token": token,
                                             "pending_ids": pending_ids})).await.map_err(|_| ())?;
            let users = allowed["users"].as_array().ok_or(())?;
            let empty = Vec::new();
            let completed = allowed["completed"].as_array().unwrap_or(&empty);
            let requests: Vec<_> = pending.into_iter()
                .filter(|r| users.iter().any(|user| user.as_str() == Some(&r.user))
                    && !completed.iter().any(|id| id.as_str() == Some(&r.request_id)))
                .collect();
            Ok(json!({"ok": true, "requests": requests}))
        }
        Command::Approve { request_id, proof } | Command::Deny { request_id, proof } => {
            let request = state.get(&request_id).await.ok_or(())?;
            if request.status != Status::Pending || request.expires_unix <= unix_now() {
                return Err(());
            }
            // The verifier receives the daemon's own request, including its real
            // SSH user, source and deadline. The adapter cannot supply these.
            let required = state.config.mobile.approvers;
            let action = if deny { "deny" } else { "approve" };
            let verified = verify(uid, json!({"action": "verify", "decision": action, "request": request, "proof": proof,
                                              "required_approvers": required})).await.map_err(|_| ())?;
            if verified["decision"] != action { return Err(()); }
            if required == 2 && !deny {
                match verified["complete"].as_bool() {
                    Some(false) => return Ok(json!(status_reply(Status::Pending))),
                    Some(true) => {}
                    None => return Err(()), // an older verifier cannot satisfy a quorum
                }
            }
            let actor = verified["actor"].as_str().ok_or(())?;
            let status = state.resolve(&request_id, if deny { Decision::Deny } else { Decision::Approve }, actor).await.map_err(|_| ())?;
            Ok(json!(status_reply(status)))
        }
    }
}

pub async fn handle(mut stream: UnixStream, state: Arc<State>, uid: u32) {
    let response = match timeout(IPC_TIMEOUT, read_frame(&mut stream)).await {
        Ok(Ok(bytes)) => match serde_json::from_slice(&bytes) {
            Ok(command) => dispatch(&state, uid, command).await,
            Err(_) => Err(()),
        },
        _ => Err(()),
    };
    let response = response.unwrap_or_else(|_| json!(Reply::denied("mobile request rejected")));
    if let Ok(mut bytes) = serde_json::to_vec(&response) {
        bytes.push(b'\n');
        let _ = timeout(IPC_TIMEOUT, stream.write_all(&bytes)).await;
    }
}
