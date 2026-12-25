//! Encrypts a file to OpenPGP public keys (ADR 0103). Encryption is all it
//! does: no signature over a message is checked, and no secret key is read.
//!
//! rPGP leaves two judgements to its caller, and both decide who can read the
//! file: whether a subkey is really bound to the primary key, and whether it is
//! still valid. An admin verified the *primary* key, and GnuPG ignores a subkey
//! the primary never signed, so one added to the member's block by somebody
//! else would go unnoticed there. It must never be encrypted to here.

use std::fs::OpenOptions;
use std::io::{BufWriter, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use pgp::composed::{Deserializable, MessageBuilder, SignedPublicKey, SignedPublicSubKey};
use pgp::crypto::sym::SymmetricKeyAlgorithm;
use pgp::packet::{Signature, SignatureType};
use pgp::types::{EncryptionKey, EskType, KeyDetails, Tag, Timestamp};

const HEADER: &str = "-----BEGIN PGP ";

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
enum KeyError {
    Invalid,
    Revoked,
    Expired,
    CannotEncrypt,
}

/// The one key in `armored` that may be encrypted to at `now`.
#[derive(Debug)]
enum Recipient {
    Subkey(Box<SignedPublicSubKey>),
    Primary(Box<SignedPublicKey>),
}

fn parse(armored: &str) -> Result<SignedPublicKey, KeyError> {
    // One block, one key: which of two an admin verified could not be told.
    if armored.matches(HEADER).count() != 1 {
        return Err(KeyError::Invalid);
    }

    let (mut keys, _) =
        SignedPublicKey::from_string_many(armored).map_err(|_| KeyError::Invalid)?;
    let key = keys.next().and_then(Result::ok).ok_or(KeyError::Invalid)?;

    match keys.next() {
        None => Ok(key),
        Some(_) => Err(KeyError::Invalid),
    }
}

fn newest<'a>(signatures: impl Iterator<Item = &'a Signature>, now: u32) -> Option<&'a Signature> {
    signatures
        .filter(|s| s.created().is_some_and(|at| at.as_secs() <= now))
        .filter(|s| !elapsed(s.created(), s.signature_expiration_time(), now))
        .max_by_key(|s| s.created().map(Timestamp::as_secs))
}

fn elapsed(
    from: Option<Timestamp>,
    after: Option<pgp::types::ExpirationDuration>,
    now: u32,
) -> bool {
    match (from, after.and_then(|d| d.as_secs())) {
        (Some(from), Some(secs)) if secs > 0 => {
            u64::from(from.as_secs()) + u64::from(secs) <= u64::from(now)
        }
        _ => false,
    }
}

/// The primary key's newest valid user-ID certification and its newest valid
/// direct-key signature, which carry its expiry and flags. Both are kept: adding
/// a designated revoker makes a newer direct-key signature that names no expiry,
/// and must not hide the one on the user ID. Other people's certifications are
/// common and are not self-signatures.
fn self_signatures(key: &SignedPublicKey, now: u32) -> Vec<&Signature> {
    let certifications = key.details.users.iter().filter_map(|user| {
        let own = user.signatures.iter().filter(|s| {
            s.verify_certification(&key.primary_key, Tag::UserId, &user.id)
                .is_ok()
        });
        newest(own, now).filter(|s| s.typ() != Some(SignatureType::CertRevocation))
    });

    let direct = key
        .details
        .direct_signatures
        .iter()
        .filter(|s| s.verify_key(&key.primary_key).is_ok());

    newest(certifications, now)
        .into_iter()
        .chain(newest(direct, now))
        .collect()
}

fn encrypts(signature: &Signature) -> bool {
    let flags = signature.key_flags();
    flags.encrypt_comms() || flags.encrypt_storage()
}

/// Whether the library can encrypt with this algorithm at all.
fn supported(key: &impl EncryptionKey) -> bool {
    key.encrypt(&mut rand::rng(), &[7; 32], EskType::V3_4)
        .is_ok()
}

fn recipient(armored: &str, now: u32) -> Result<Recipient, KeyError> {
    let key = parse(armored)?;

    // Any revocation counts, also one that cannot be checked here (made by a
    // designated revoker): the safe answer is not to use the key.
    if !key.details.revocation_signatures.is_empty() {
        return Err(KeyError::Revoked);
    }

    let own = self_signatures(&key, now);
    if own.is_empty() {
        return Err(KeyError::Invalid);
    }

    let created = Some(key.primary_key.created_at());
    if own
        .iter()
        .any(|s| elapsed(created, s.key_expiration_time(), now))
    {
        return Err(KeyError::Expired);
    }
    let primary_encrypts = own.iter().any(|s| encrypts(s));

    let mut refused = KeyError::CannotEncrypt;
    let mut usable: Vec<&SignedPublicSubKey> = Vec::new();

    for subkey in &key.public_subkeys {
        let bindings = subkey.signatures.iter().filter(|s| {
            s.typ() == Some(SignatureType::SubkeyBinding)
                && s.verify_subkey_binding(&key.primary_key, &subkey.key)
                    .is_ok()
        });
        let Some(binding) = newest(bindings, now).filter(|s| encrypts(s)) else {
            continue;
        };

        let revoked = subkey
            .signatures
            .iter()
            .any(|s| s.typ() == Some(SignatureType::SubkeyRevocation));

        if revoked {
            refused = KeyError::Revoked;
        } else if elapsed(
            Some(subkey.key.created_at()),
            binding.key_expiration_time(),
            now,
        ) {
            refused = KeyError::Expired;
        } else if supported(&subkey.key) {
            usable.push(subkey);
        }
    }

    // The newest, as GnuPG chooses.
    if let Some(subkey) = usable
        .into_iter()
        .max_by_key(|s| s.key.created_at().as_secs())
    {
        return Ok(Recipient::Subkey(Box::new(subkey.clone())));
    }

    if primary_encrypts && supported(&key.primary_key) {
        return Ok(Recipient::Primary(Box::new(key)));
    }

    Err(refused)
}

fn fingerprint(armored: &str) -> Result<String, KeyError> {
    Ok(parse(armored)?
        .primary_key
        .fingerprint()
        .as_bytes()
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect())
}

/// Encrypts `source` to every key into a new file at `target`, mode 0600.
/// SEIPD v1 with AES-256, which every GnuPG since 1.4 can open.
fn encrypt(armored: &[String], source: &Path, target: &Path, now: u32) -> Result<(), String> {
    if armored.is_empty() {
        return Err("no recipient".into());
    }

    let mut rng = rand::rng();
    let mut message =
        MessageBuilder::from_file(source).seipd_v1(&mut rng, SymmetricKeyAlgorithm::AES256);

    for key in armored {
        match recipient(key, now).map_err(|e| format!("unusable key: {e:?}"))? {
            Recipient::Subkey(k) => message.encrypt_to_key(&mut rng, &k.key),
            Recipient::Primary(k) => message.encrypt_to_key(&mut rng, &k.primary_key),
        }
        .map_err(|e| e.to_string())?;
    }

    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(target)
        .map_err(|e| e.to_string())?;
    let mut out = BufWriter::new(file);

    message
        .to_writer(&mut rng, &mut out)
        .map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())
}

// The NIF glue is `cfg(not(test))`: a test binary has no BEAM to link against.
#[cfg(not(test))]
mod glue {
    use super::{encrypt, fingerprint, recipient, KeyError};
    use rustler::{Atom, Error, NifResult};
    use std::path::Path;

    rustler::atoms! { ok, invalid, revoked, expired, cannot_encrypt }

    fn reason(error: KeyError) -> Error {
        Error::Term(Box::new(match error {
            KeyError::Invalid => invalid(),
            KeyError::Revoked => revoked(),
            KeyError::Expired => expired(),
            KeyError::CannotEncrypt => cannot_encrypt(),
        }))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn check_key(armored: &str, now: u32) -> NifResult<(Atom, String)> {
        recipient(armored, now).map_err(reason)?;
        Ok((ok(), fingerprint(armored).map_err(reason)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn encrypt_file(keys: Vec<String>, source: &str, target: &str, now: u32) -> NifResult<Atom> {
        encrypt(&keys, Path::new(source), Path::new(target), now)
            .map(|()| ok())
            .map_err(|message| Error::Term(Box::new(message)))
    }

    rustler::init!("Elixir.Baudrate.DataPortability.PGP");
}

#[cfg(test)]
mod tests {
    use super::*;
    use pgp::composed::{
        ArmorOptions, EncryptionCaps, KeyType, Message, SecretKeyParamsBuilder, SignedSecretKey,
        SubkeyParamsBuilder,
    };
    use pgp::crypto::ecc_curve::ECCCurve;
    use pgp::types::Password;
    use std::io::Read;

    fn generate(encrypting: bool) -> SignedSecretKey {
        let mut subkey = SubkeyParamsBuilder::default();
        if encrypting {
            subkey
                .key_type(KeyType::ECDH(ECCCurve::Curve25519Legacy))
                .can_encrypt(EncryptionCaps::All);
        } else {
            subkey.key_type(KeyType::Ed25519Legacy).can_sign(true);
        }

        SecretKeyParamsBuilder::default()
            .key_type(KeyType::Ed25519Legacy)
            .can_certify(true)
            .can_sign(true)
            .primary_user_id("Test <test@example.com>".into())
            .subkeys(vec![subkey.build().unwrap()])
            .build()
            .unwrap()
            .generate(&mut rand::rng())
            .unwrap()
    }

    fn armor(key: &SignedPublicKey) -> String {
        key.to_armored_string(ArmorOptions::default()).unwrap()
    }

    fn now() -> u32 {
        Timestamp::now().as_secs()
    }

    #[test]
    fn a_file_reads_back_with_the_secret_key_and_is_private() {
        use std::os::unix::fs::PermissionsExt;

        let secret = generate(true);
        let dir = std::env::temp_dir().join(format!("baudrate-pgp-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (source, target) = (dir.join("in.zip"), dir.join("out.pgp"));
        let plain = vec![42u8; 3 * 1024 * 1024];
        std::fs::write(&source, &plain).unwrap();
        let _ = std::fs::remove_file(&target);

        let keys = [armor(&secret.to_public_key())];
        encrypt(&keys, &source, &target, now()).unwrap();
        // Never written over.
        assert!(encrypt(&keys, &source, &target, now()).is_err());

        let mode = std::fs::metadata(&target).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);

        let file = std::io::BufReader::new(std::fs::File::open(&target).unwrap());
        let mut message = Message::from_bytes(file)
            .unwrap()
            .decrypt(&Password::empty(), &secret)
            .unwrap();
        let mut read = Vec::new();
        message.read_to_end(&mut read).unwrap();
        assert!(read == plain);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_signing_only_key_is_refused() {
        let key = armor(&generate(false).to_public_key());
        assert_eq!(fingerprint(&key).unwrap().len(), 40);
        assert_eq!(recipient(&key, now()).unwrap_err(), KeyError::CannotEncrypt);
    }

    #[test]
    fn a_subkey_the_primary_did_not_sign_is_never_used() {
        let mut member = generate(true).to_public_key();
        let attacker = generate(true).to_public_key();
        let own = member.public_subkeys[0].key.fingerprint();

        member
            .public_subkeys
            .insert(0, attacker.public_subkeys[0].clone());
        match recipient(&armor(&member), now()).unwrap() {
            Recipient::Subkey(k) => assert_eq!(k.key.fingerprint(), own),
            Recipient::Primary(_) => panic!("the primary only signs"),
        }

        member.public_subkeys.truncate(1);
        assert_eq!(
            recipient(&armor(&member), now()).unwrap_err(),
            KeyError::CannotEncrypt
        );
    }

    #[test]
    fn anything_but_one_public_key_is_refused() {
        let one = armor(&generate(true).to_public_key());
        let two = format!("{one}\n{}", armor(&generate(true).to_public_key()));
        let secret = generate(true)
            .to_armored_string(ArmorOptions::default())
            .unwrap();
        for text in ["", "not a key", &two, &secret, &one[..one.len() / 2]] {
            assert_eq!(recipient(text, now()).unwrap_err(), KeyError::Invalid);
        }
    }
}
