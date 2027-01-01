"use strict";

const statusText = document.querySelector("#status");
const keyButton = document.querySelector("#security-key");
const returnButton = document.querySelector("#return-to-app");

function fromBase64URL(value) {
    const standard = value.replace(/-/g, "+").replace(/_/g, "/");
    return Uint8Array.from(atob(standard), char => char.charCodeAt(0));
}

function base64URL(value) {
    const bytes = new Uint8Array(value);
    let binary = "";
    for (const byte of bytes) {
        binary += String.fromCharCode(byte);
    }
    return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

const options = new URLSearchParams(location.hash.slice(1));
const mode = options.get("mode");
const challenge = options.get("challenge");
const handle = options.get("handle");
const state = options.get("state");
const ids = options.get("keys")?.split(",").filter(Boolean) ?? (mode === "get" ? [handle] : []);
const identifier = /^[A-Za-z0-9_-]{1,683}$/;
const descriptors = () => ids.map(id => ({ type: "public-key", id: fromBase64URL(id), transports: ["nfc", "usb"] }));
const nonce = /^[A-Za-z0-9_-]{43}$/;
const host = location.hostname;

document.querySelector("#host").textContent = host;
if (location.hash) history.replaceState(null, "", location.pathname);

if (window.isSecureContext && window.PublicKeyCredential && ["create", "get"].includes(mode)
    && nonce.test(challenge ?? "") && nonce.test(state ?? "") && identifier.test(handle ?? "")
    && ids.length <= 5 && ids.every(id => identifier.test(id ?? ""))
    && (mode === "create" ? handle.length <= 86 : ids.length > 0)) {
    keyButton.hidden = false;
    statusText.textContent = mode === "create"
        ? "登録するYubiKeyを用意してください。"
        : "このサーバーに登録したYubiKeyを用意してください。";

    keyButton.addEventListener("click", async () => {
        keyButton.disabled = true;
        statusText.textContent = "iOSの案内に従い、必要に応じてPINを入力してください。";
        try {
            const common = { challenge: fromBase64URL(challenge), timeout: 60_000 };
            const response = mode === "create"
                ? await navigator.credentials.create({
                    publicKey: {
                        ...common,
                        rp: { id: host, name: "DisnanaSASPAM" },
                        user: { id: fromBase64URL(handle), name: "SSH承認", displayName: "SSH承認" },
                        pubKeyCredParams: [{ type: "public-key", alg: -7 }],
                        authenticatorSelection: {
                            authenticatorAttachment: "cross-platform",
                            residentKey: "discouraged",
                            userVerification: "required",
                        },
                        excludeCredentials: descriptors(),
                        attestation: "none",
                    },
                })
                : await navigator.credentials.get({
                    publicKey: {
                        ...common,
                        rpId: host,
                        allowCredentials: descriptors(),
                        userVerification: "required",
                    },
                });

            if (!response || response.authenticatorAttachment === "platform") {
                throw new Error("External security key required");
            }
            const fields = { clientDataJSON: base64URL(response.response.clientDataJSON) };
            if (mode === "create") {
                fields.attestationObject = base64URL(response.response.attestationObject);
            } else {
                fields.authenticatorData = base64URL(response.response.authenticatorData);
                fields.signature = base64URL(response.response.signature);
            }
            const result = base64URL(new TextEncoder().encode(JSON.stringify({
                id: response.id, rawId: base64URL(response.rawId), type: response.type, response: fields,
            })));
            const callback = new URL("disnana-saspam-key://credential");
            callback.search = new URLSearchParams({ state, result }).toString();
            keyButton.hidden = true;
            returnButton.hidden = false;
            returnButton.onclick = () => location.assign(callback.href);
            statusText.textContent = "キーを確認しました。アプリに戻って処理を完了してください。";
        } catch {
            statusText.textContent = "YubiKeyを確認できませんでした。接続とPINを確認して再試行してください。";
        } finally {
            keyButton.disabled = false;
        }
    });
}
