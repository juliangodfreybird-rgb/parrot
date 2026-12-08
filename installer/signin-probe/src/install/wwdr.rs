use std::{io::Write, process::Command, time::SystemTime};

use rsa::{Pkcs1v15Sign, RsaPublicKey, pkcs8::DecodePublicKey};
use security_framework::{
    certificate::SecCertificate,
    item::{ItemClass, ItemSearchOptions, Limit, Reference, SearchResult},
};
use sha2::{Digest, Sha256};
use x509_cert::{
    Certificate,
    der::{Decode, Encode, asn1::ObjectIdentifier},
};

use super::Result;

// DER certificates published at https://www.apple.com/certificateauthority/.
const G3: &[u8] = include_bytes!("AppleWWDRCAG3.cer");
const APPLE_ROOT: &[u8] = include_bytes!("AppleIncRootCertificate.cer");
const G3_SHA256: &str = "dcf21878c77f4198e4b4614f03d696d89c66c66008d4244e1b99161aac91601f";
const ROOT_SHA256: &str = "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024";
const CHAIN_ERROR: &str = "signing_failed — macOS could not validate the selected signing identity. Check its certificate chain in Keychain Access.";
const IMPORT_ERROR: &str = "signing_failed — Could not add Apple’s WWDR G3 certificate. Unlock your login keychain and try again.";

fn sha256(der: &[u8]) -> String {
    format!("{:x}", Sha256::digest(der))
}

fn pinned_certificate(der: &[u8], expected: &str) -> Result<Certificate> {
    let error = "signing_failed — The bundled Apple certificate could not be verified.";
    if sha256(der) != expected {
        return Err(error.into());
    }
    Certificate::from_der(der).map_err(|_| error.into())
}

// The pinned CA certificates establish the issuer path before we import anything.
fn verify_issuer(child: &Certificate, issuer: &Certificate) -> Result<()> {
    const RSA_SHA256: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.2.840.113549.1.1.11");
    let now = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map_err(|_| CHAIN_ERROR)?;
    let tbs = &child.tbs_certificate;
    if tbs.issuer != issuer.tbs_certificate.subject
        || child.signature_algorithm.oid != RSA_SHA256
        || tbs.signature != child.signature_algorithm
        || now < tbs.validity.not_before.to_unix_duration()
        || now > tbs.validity.not_after.to_unix_duration()
    {
        return Err(CHAIN_ERROR.into());
    }
    let spki = issuer
        .tbs_certificate
        .subject_public_key_info
        .to_der()
        .map_err(|_| CHAIN_ERROR)?;
    let key = RsaPublicKey::from_public_key_der(&spki).map_err(|_| CHAIN_ERROR)?;
    key.verify(
        Pkcs1v15Sign::new::<Sha256>(),
        &Sha256::digest(tbs.to_der().map_err(|_| CHAIN_ERROR)?),
        child.signature.as_bytes().ok_or(CHAIN_ERROR)?,
    )
    .map_err(|_| CHAIN_ERROR.into())
}

fn valid_identity(output: &[u8], fingerprint: &str) -> bool {
    String::from_utf8_lossy(output).lines().any(|line| {
        let mut words = line.split_whitespace();
        words.next().is_some_and(|index| index.ends_with(')')) && words.next() == Some(fingerprint)
    })
}

fn identity_resolves(fingerprint: &str) -> Result<bool> {
    let output = Command::new("/usr/bin/security")
        .args(["find-identity", "-v", "-p", "codesigning"])
        .output()
        .map_err(|_| CHAIN_ERROR)?;
    if !output.status.success() {
        return Err(CHAIN_ERROR.into());
    }
    Ok(valid_identity(&output.stdout, fingerprint))
}

fn g3_is_installed() -> Result<bool> {
    let mut query = ItemSearchOptions::new();
    query
        .class(ItemClass::certificate())
        .load_refs(true)
        .limit(Limit::All);
    match query.search() {
        Ok(items) => Ok(items.into_iter().any(|item| {
            matches!(item, SearchResult::Ref(Reference::Certificate(cert)) if cert.to_der() == G3)
        })),
        Err(error) if error.code() == crate::provision::NOT_FOUND => Ok(false),
        Err(_) => Err(CHAIN_ERROR.into()),
    }
}

fn import_g3() -> Result<()> {
    let output = Command::new("/usr/bin/security")
        .args(["login-keychain", "-d", "user"])
        .output()
        .map_err(|_| IMPORT_ERROR)?;
    let keychain = String::from_utf8_lossy(&output.stdout);
    let keychain = keychain
        .trim()
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .filter(|s| output.status.success() && std::path::Path::new(s).is_absolute())
        .ok_or(IMPORT_ERROR)?;
    let mut file = tempfile::NamedTempFile::with_suffix(".cer").map_err(|_| IMPORT_ERROR)?;
    file.write_all(G3).map_err(|_| IMPORT_ERROR)?;
    let output = Command::new("/usr/bin/security")
        .args(["add-certificates", "-k", keychain])
        .arg(file.path())
        .output()
        .map_err(|_| IMPORT_ERROR)?;
    if output.status.success() {
        eprintln!(
            "Added Apple’s WWDR G3 certificate to your login keychain so macOS can verify the signing certificate."
        );
        Ok(())
    } else if g3_is_installed()? {
        // Another process may have installed the certificate since our check.
        Ok(())
    } else {
        Err(IMPORT_ERROR.into())
    }
}

fn ensure_chain(
    resolves: impl Fn() -> Result<bool>,
    installed: impl FnOnce() -> Result<bool>,
    verify_bundled_chain: impl FnOnce() -> Result<()>,
    import: impl FnOnce() -> Result<()>,
) -> Result<()> {
    if resolves()? {
        return Ok(());
    }
    if installed()? {
        return Err(CHAIN_ERROR.into());
    }
    verify_bundled_chain()?;
    import()?;
    if resolves()? {
        Ok(())
    } else {
        Err(CHAIN_ERROR.into())
    }
}

pub(super) fn ensure_signing_chain(leaf: &SecCertificate, fingerprint: &str) -> Result<()> {
    ensure_chain(
        || identity_resolves(fingerprint),
        g3_is_installed,
        || {
            let g3 = pinned_certificate(G3, G3_SHA256)?;
            let root = pinned_certificate(APPLE_ROOT, ROOT_SHA256)?;
            verify_issuer(&g3, &root)?;
            let leaf = Certificate::from_der(&leaf.to_der()).map_err(|_| CHAIN_ERROR)?;
            verify_issuer(&leaf, &g3)
        },
        import_g3,
    )
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;

    #[test]
    fn bundled_intermediate_matches_pin_and_chains_to_apple_root() {
        let g3 = pinned_certificate(G3, G3_SHA256).unwrap();
        let root = pinned_certificate(APPLE_ROOT, ROOT_SHA256).unwrap();
        verify_issuer(&g3, &root).unwrap();
        assert!(verify_issuer(&g3, &g3).is_err());
        let mut modified = G3.to_vec();
        modified[0] ^= 1;
        assert!(pinned_certificate(&modified, G3_SHA256).is_err());
    }

    #[test]
    fn matches_only_the_selected_identity() {
        let output = b"  1) AABB \"Apple Development: Example\"\n     1 valid identities found\n";
        assert!(valid_identity(output, "AABB"));
        assert!(!valid_identity(output, "AAB"));
        assert!(!valid_identity(output, "1"));
        assert!(!valid_identity(b"  0 valid identities found\n", "AABB"));
    }

    #[test]
    fn imports_only_when_missing_and_verifies_again_afterward() {
        for resolves_after_import in [true, false] {
            let imports = Cell::new(0);
            let checked = Cell::new(false);
            let result = ensure_chain(
                || Ok(resolves_after_import && imports.get() == 1),
                || Ok(false),
                || {
                    checked.set(true);
                    Ok(())
                },
                || {
                    assert!(checked.get());
                    imports.set(imports.get() + 1);
                    Ok(())
                },
            );
            assert_eq!(imports.get(), 1);
            assert_eq!(result.is_ok(), resolves_after_import);
        }
    }

    #[test]
    fn never_imports_for_a_valid_identity_an_existing_g3_or_a_failed_verification() {
        assert!(ensure_chain(|| Ok(true), || panic!(), || panic!(), || panic!()).is_ok());
        assert!(ensure_chain(|| Ok(false), || Ok(true), || panic!(), || panic!()).is_err());
        assert!(
            ensure_chain(
                || Ok(false),
                || Ok(false),
                || Err(CHAIN_ERROR.into()),
                || panic!(),
            )
            .is_err()
        );
    }
}
