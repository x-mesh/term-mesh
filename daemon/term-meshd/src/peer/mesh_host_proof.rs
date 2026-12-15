use std::fs::OpenOptions;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;

use anyhow::{anyhow, ensure, Context};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use serde_json::{json, Value};
use zeroize::Zeroizing;

use crate::sync::{
    daemon_keychain, KeychainBackend, KeychainError, KeychainItem, KeychainProtection,
};

pub(crate) const CAPABILITY: &str = "mesh.host-proof.v1";
pub(crate) const METHOD: &str = "mesh-host-ed25519-v1";
const DOMAIN: &[u8] = b"term-mesh/mesh-host-proof/v1\0";

#[derive(Debug, Eq, PartialEq)]
pub(crate) struct HostPrincipal {
    pub(crate) fingerprint: [u8; 32],
}

pub(crate) struct Challenge {
    pub(crate) nonce: [u8; 32],
    pub(crate) recipient: [u8; 32],
}

fn host_key() -> anyhow::Result<SigningKey> {
    let directory = dirs::data_local_dir()
        .context("host identity has no local data directory")?
        .join("term-mesh");
    std::fs::create_dir_all(&directory)?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(directory.join("mesh-host-key.lock"))?;
    // Serialize first use across daemon processes that share the keychain.
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }

    load_or_create_key(daemon_keychain().as_ref())
}

fn load_or_create_key(backend: &dyn KeychainBackend) -> anyhow::Result<SigningKey> {
    let item = KeychainItem {
        service: "com.term-mesh.mesh-host-identity".into(),
        account: "ed25519-v1".into(),
        protection: KeychainProtection::AfterFirstUnlockThisDeviceOnly,
    };
    let seed = match backend.get(&item) {
        Ok(bytes) => {
            let mut seed = Zeroizing::new([0; 32]);
            ensure!(bytes.len() == seed.len(), "invalid stored mesh host key");
            seed.copy_from_slice(&bytes);
            seed
        }
        Err(KeychainError::NotFound) => {
            let seed = Zeroizing::new(random_nonce()?);
            backend.put(&item, seed.as_ref())?;
            seed
        }
        Err(error) => return Err(error.into()),
    };
    Ok(SigningKey::from_bytes(&seed))
}

static MACHINE_KEY: std::sync::OnceLock<[u8; 32]> = std::sync::OnceLock::new();
static MACHINE_KEY_FETCHING: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// This machine's public key for a `host.machine-key.v1` handshake, without
/// waiting. The keychain read takes a cross-process lock, so a handshake must
/// not sit on it: before the first read finishes this answers `None` (the
/// client records no key for that connection) and starts the read.
pub(crate) fn cached_machine_key() -> Option<[u8; 32]> {
    if let Some(key) = MACHINE_KEY.get() {
        return Some(*key);
    }
    warm_machine_key();
    None
}

/// Start one background keychain read unless the key is known or a read is
/// already running. A failed read is retried by the next caller.
pub(crate) fn warm_machine_key() {
    use std::sync::atomic::Ordering;
    if MACHINE_KEY.get().is_some() || MACHINE_KEY_FETCHING.swap(true, Ordering::AcqRel) {
        return;
    }
    tokio::spawn(async {
        let _ = machine_key().await;
        MACHINE_KEY_FETCHING.store(false, Ordering::Release);
    });
}

/// This machine's public key, read from the keychain on the first success and
/// kept after it.
async fn machine_key() -> Option<[u8; 32]> {
    if let Some(key) = MACHINE_KEY.get() {
        return Some(*key);
    }
    let key = tokio::task::spawn_blocking(|| host_key().map(|k| k.verifying_key().to_bytes()))
        .await
        .ok()?
        .ok()?;
    Some(*MACHINE_KEY.get_or_init(|| key))
}

pub(crate) fn random_nonce() -> anyhow::Result<[u8; 32]> {
    let mut nonce = [0; 32];
    getrandom::getrandom(&mut nonce)
        .map_err(|error| anyhow!("secure random unavailable: {error}"))?;
    Ok(nonce)
}

impl Challenge {
    pub(crate) async fn issue() -> Option<Self> {
        tokio::task::spawn_blocking(|| -> anyhow::Result<Self> {
            Ok(Self {
                nonce: random_nonce()?,
                recipient: host_key()?.verifying_key().to_bytes(),
            })
        })
        .await
        .ok()?
        .ok()
    }

    pub(crate) fn verify(self, sender: &[u8], signature: &[u8]) -> anyhow::Result<HostPrincipal> {
        let sender = VerifyingKey::from_bytes(sender.try_into()?)?;
        let signature = Signature::from_slice(signature)?;
        sender.verify_strict(
            &signed_message(sender.as_bytes(), &self.recipient, &self.nonce),
            &signature,
        )?;
        Ok(HostPrincipal {
            fingerprint: *blake3::hash(sender.as_bytes()).as_bytes(),
        })
    }
}

fn signed_message(sender: &[u8; 32], recipient: &[u8; 32], nonce: &[u8; 32]) -> Vec<u8> {
    [
        DOMAIN,
        sender.as_slice(),
        recipient.as_slice(),
        nonce.as_slice(),
    ]
    .concat()
}

fn sign(key: &SigningKey, challenge: &Challenge) -> ([u8; 32], [u8; 64]) {
    let sender = key.verifying_key().to_bytes();
    let signature = key.sign(&signed_message(
        &sender,
        &challenge.recipient,
        &challenge.nonce,
    ));
    (sender, signature.to_bytes())
}

pub(crate) fn local_rpc(method: &str, params: &Value) -> anyhow::Result<Value> {
    with_local_key(&host_key()?, method, params)
}

fn with_local_key(key: &SigningKey, method: &str, params: &Value) -> anyhow::Result<Value> {
    let recipient = key.verifying_key().to_bytes();
    match method {
        "mesh.host_proof.public_key" => Ok(json!({"public_key": hex::encode(recipient)})),
        // With `public_key`, another host's key: the app records the
        // fingerprint of each host it connects to, to find a route back to it
        // from a verified principal.
        "mesh.host_proof.fingerprint" => {
            let key = if params.get("public_key").is_some() {
                hex_param::<32>(params, "public_key")?
            } else {
                recipient
            };
            Ok(json!({"fingerprint": blake3::hash(&key).to_hex().as_str()}))
        }
        "mesh.host_proof.sign" => {
            let challenge = Challenge {
                nonce: hex_param(params, "nonce")?,
                recipient: hex_param(params, "recipient")?,
            };
            let (sender, signature) = sign(key, &challenge);
            Ok(json!({"sender": hex::encode(sender), "signature": hex::encode(signature)}))
        }
        "mesh.host_proof.verify" => {
            let challenge = Challenge {
                nonce: hex_param(params, "nonce")?,
                recipient,
            };
            ensure!(
                recipient == hex_param::<32>(params, "recipient")?,
                "mesh host key changed"
            );
            let principal = challenge.verify(
                &hex_param::<32>(params, "sender")?,
                &hex_param::<64>(params, "signature")?,
            )?;
            Ok(json!({"fingerprint": hex::encode(principal.fingerprint)}))
        }
        _ => Err(anyhow!("unknown mesh host proof method")),
    }
}

fn hex_param<const N: usize>(params: &Value, name: &'static str) -> anyhow::Result<[u8; N]> {
    let encoded = params[name].as_str().context(name)?;
    let mut bytes = [0; N];
    hex::decode_to_slice(encoded, &mut bytes).with_context(|| format!("invalid {name}"))?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_daemon_reuses_its_key_and_returns_only_proof_material() {
        let directory = tempfile::tempdir().unwrap();
        let backend = crate::sync::FileKeychain::new(directory.path());
        let sender = load_or_create_key(&backend).unwrap();
        let restarted = load_or_create_key(&backend).unwrap();
        assert_eq!(sender.verifying_key(), restarted.verifying_key());

        let recipient = SigningKey::from_bytes(&[42; 32]);
        let recipient_key =
            with_local_key(&recipient, "mesh.host_proof.public_key", &json!({})).unwrap();
        let mut request = json!({
            "recipient": recipient_key["public_key"],
            "nonce": hex::encode([40; 32]),
        });
        let proof = with_local_key(&sender, "mesh.host_proof.sign", &request).unwrap();
        assert_eq!(proof.as_object().unwrap().len(), 2);
        request["sender"] = proof["sender"].clone();
        request["signature"] = proof["signature"].clone();
        assert_eq!(
            with_local_key(&recipient, "mesh.host_proof.verify", &request).unwrap(),
            json!({"fingerprint": blake3::hash(sender.verifying_key().as_bytes()).to_hex().as_str()})
        );
        assert!(with_local_key(&sender, "mesh.host_proof.verify", &request).is_err());
    }

    #[test]
    fn the_fingerprint_of_another_key_matches_the_principal_a_proof_gives() {
        let local = SigningKey::from_bytes(&[7; 32]);
        let other = SigningKey::from_bytes(&[8; 32]);
        let own = with_local_key(&local, "mesh.host_proof.fingerprint", &json!({})).unwrap();
        assert_eq!(
            own["fingerprint"],
            blake3::hash(local.verifying_key().as_bytes())
                .to_hex()
                .as_str()
        );
        let theirs = with_local_key(
            &local,
            "mesh.host_proof.fingerprint",
            &json!({"public_key": hex::encode(other.verifying_key().as_bytes())}),
        )
        .unwrap();
        assert_eq!(
            theirs["fingerprint"],
            blake3::hash(other.verifying_key().as_bytes())
                .to_hex()
                .as_str()
        );
        assert!(with_local_key(
            &local,
            "mesh.host_proof.fingerprint",
            &json!({"public_key": "zz"})
        )
        .is_err());
    }

    #[test]
    fn proof_binds_both_keys_and_the_connection_nonce() {
        let signer = SigningKey::from_bytes(&[1; 32]);
        let challenge = Challenge {
            nonce: [2; 32],
            recipient: [3; 32],
        };
        let (sender, signature) = sign(&signer, &challenge);
        assert_eq!(
            challenge.verify(&sender, &signature).unwrap().fingerprint,
            *blake3::hash(&sender).as_bytes()
        );
        assert!(Challenge {
            nonce: [4; 32],
            recipient: [3; 32]
        }
        .verify(&sender, &signature)
        .is_err());
        assert!(Challenge {
            nonce: [2; 32],
            recipient: [4; 32]
        }
        .verify(&sender, &signature)
        .is_err());
        let impostor = SigningKey::from_bytes(&[5; 32]).verifying_key().to_bytes();
        assert!(Challenge {
            nonce: [2; 32],
            recipient: [3; 32]
        }
        .verify(&impostor, &signature)
        .is_err());
    }
}
