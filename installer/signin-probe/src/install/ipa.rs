use std::{
    collections::HashSet,
    fs::{self, File, OpenOptions, Permissions},
    io::{self, Read, Seek, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt, symlink},
    path::{Path, PathBuf},
    process::{Command, Output},
};

use plist::{Dictionary, Value};
use sha2::{Digest, Sha256};
use tempfile::{NamedTempFile, TempDir};
use zip::{ZipArchive, ZipWriter, write::SimpleFileOptions};

use super::{Result, diagnostic};

const SOURCE_BUNDLE: &str = "app.parrot.ParrotPhone";
const APP_PATH: &str = "Payload/ParrotPhone.app";
const APP_ID: &str = "application-identifier";
const TEAM_ID: &str = "com.apple.developer.team-identifier";
const DEBUG: &str = "get-task-allow";
const GROUPS: &str = "keychain-access-groups";
const MAX_ARCHIVE_BYTES: u64 = 1024 * 1024 * 1024;
const MAX_EXPANDED_BYTES: u64 = 2 * MAX_ARCHIVE_BYTES;
const MAX_ENTRIES: usize = 32_768;

pub(super) struct SigningPlan<'a> {
    pub bundle: &'a str,
    pub team: &'a str,
    pub profile: &'a Dictionary,
    pub profile_bytes: &'a [u8],
    pub fingerprint: &'a str,
    pub sensitive: &'a [&'a str],
}

pub(super) struct SignedIpa {
    _workspace: TempDir,
    file: PathBuf,
}

impl SignedIpa {
    pub fn path(&self) -> &Path {
        &self.file
    }
}

fn invalid(reason: &str) -> String {
    format!("ipa_invalid — {reason}")
}

pub(super) fn snapshot(input: &Path, expected: &str, directory: &Path) -> Result<NamedTempFile> {
    let input = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(input)
        .map_err(|_| invalid("Could not open the input IPA."))?;
    let input_error = |_| invalid("Could not read the input IPA.");
    if !input.metadata().map_err(input_error)?.is_file() {
        return Err(invalid("The input IPA must be a regular file."));
    }
    let stage_error = |_| invalid("Could not create a private snapshot of the input IPA.");
    let mut snapshot = NamedTempFile::new_in(directory).map_err(stage_error)?;
    let mut input = input.take(MAX_ARCHIVE_BYTES + 1);
    let mut digest = Sha256::new();
    let mut buffer = vec![0; 1024 * 1024];
    let mut total = 0;
    loop {
        let count = input.read(&mut buffer).map_err(input_error)?;
        if count == 0 {
            break;
        }
        total += count as u64;
        if total > MAX_ARCHIVE_BYTES {
            return Err(invalid("The input IPA exceeds 1 GiB."));
        }
        digest.update(&buffer[..count]);
        snapshot.write_all(&buffer[..count]).map_err(stage_error)?;
    }
    if format!("{:x}", digest.finalize()) != expected {
        return Err(invalid(
            "The input IPA does not match the expected SHA-256.",
        ));
    }
    snapshot.as_file_mut().rewind().map_err(stage_error)?;
    Ok(snapshot)
}

fn entry_path(name: &str) -> Result<&Path> {
    let name = name.strip_suffix('/').unwrap_or(name);
    if name.split('/').any(|part| {
        matches!(part, "" | "." | "..")
            || part.contains(['\\', ':'])
            || part.chars().any(char::is_control)
    }) {
        return Err(invalid("The archive contains an unsafe path."));
    }
    Ok(Path::new(name))
}

fn framework_root(path: &Path) -> Option<PathBuf> {
    let mut current = PathBuf::new();
    for part in path {
        current.push(part);
        if current.extension().is_some_and(|ext| ext == "framework") {
            return Some(current);
        }
    }
    None
}

fn extract(file: &File, directory: &Path) -> Result<()> {
    let zip_error = |_| invalid("Could not read the ZIP archive.");
    let stage_error = |_| invalid("Could not extract the archive into private staging.");
    let mut archive = ZipArchive::new(file).map_err(zip_error)?;
    if archive.len() > MAX_ENTRIES {
        return Err(invalid("The archive has too many entries."));
    }
    let mut seen = HashSet::new();
    let mut links = Vec::new();
    let mut remaining = MAX_EXPANDED_BYTES;
    for index in 0..archive.len() {
        let mut entry = archive.by_index(index).map_err(zip_error)?;
        let name = std::str::from_utf8(entry.name_raw())
            .map_err(|_| invalid("ZIP entry names must be valid UTF-8."))?;
        let relative = entry_path(name)?;
        if !seen.insert(relative.to_owned()) {
            return Err(invalid("The archive contains a duplicate ZIP path."));
        }
        if relative == Path::new("Payload") && entry.is_dir() {
            continue;
        }
        if !relative.starts_with(APP_PATH) {
            return Err(invalid("Expected a single ParrotPhone app under Payload."));
        }
        let output = directory.join(relative);
        let parent = output
            .parent()
            .ok_or_else(|| invalid("Missing ZIP entry parent."))?;
        fs::create_dir_all(parent).map_err(stage_error)?;
        let mode = entry.unix_mode().unwrap_or(0);
        if entry.is_symlink() {
            let framework = framework_root(relative)
                .filter(|root| root != relative)
                .ok_or_else(|| invalid("Symbolic links must be inside a framework."))?;
            if entry.size() > 4096 {
                return Err(invalid("A framework symbolic link target is too long."));
            }
            let mut target = String::new();
            (&mut entry)
                .take(4097)
                .read_to_string(&mut target)
                .map_err(stage_error)?;
            let target = entry_path(&target)?;
            links.push((output, target.to_owned(), directory.join(framework)));
        } else if entry.is_dir() {
            if !matches!(mode & 0o170000, 0 | 0o040000) {
                return Err(invalid("ZIP directory has an invalid file type."));
            }
            fs::create_dir_all(output).map_err(stage_error)?;
        } else {
            if !matches!(mode & 0o170000, 0 | 0o100000) || entry.size() > remaining {
                return Err(invalid("ZIP file type or expanded size is unsupported."));
            }
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(output)
                .map_err(stage_error)?;
            let written =
                io::copy(&mut (&mut entry).take(remaining + 1), &mut file).map_err(stage_error)?;
            if written > remaining || written != entry.size() {
                return Err(invalid("Expanded ZIP size does not match its directory."));
            }
            remaining -= written;
            file.set_permissions(Permissions::from_mode(0o600 | mode & 0o111))
                .map_err(stage_error)?;
        }
    }
    // Defer links so filesystem writes can never traverse a link from the archive.
    for (link, target, _) in &links {
        symlink(target, link).map_err(stage_error)?;
    }
    for (link, _, root) in links {
        let real = link
            .canonicalize()
            .map_err(|_| invalid("A framework symbolic link is dangling or cyclic."))?;
        let root = root.canonicalize().map_err(stage_error)?;
        if real == root || !real.starts_with(root) {
            return Err(invalid("A framework symbolic link escapes its bundle."));
        }
    }
    Ok(())
}

fn rewrite_info(path: &Path, bundle: &str) -> Result<String> {
    let mut info = Value::from_file(path)
        .ok()
        .and_then(Value::into_dictionary)
        .ok_or_else(|| invalid("The app has no readable Info.plist dictionary."))?;
    let string = |key| info.get(key).and_then(Value::as_string);
    if string("CFBundleIdentifier") != Some(SOURCE_BUNDLE)
        || string("CFBundlePackageType") != Some("APPL")
    {
        return Err(invalid(
            "The IPA must contain the original ParrotPhone app.",
        ));
    }
    let executable = string("CFBundleExecutable")
        .filter(|name| entry_path(name).is_ok() && !name.contains('/'))
        .ok_or_else(|| invalid("Missing or invalid CFBundleExecutable."))?
        .to_owned();
    if !path.with_file_name(&executable).is_file() {
        return Err(invalid("The app executable is missing."));
    }
    info.insert("CFBundleIdentifier".into(), Value::String(bundle.into()));
    Value::Dictionary(info)
        .to_file_binary(path)
        .map_err(|_| invalid("Could not rewrite Info.plist."))?;
    Ok(executable)
}

fn permits(allowed: &Value, requested: &Value) -> bool {
    match (allowed, requested) {
        (Value::Array(allowed), Value::Array(requested)) => {
            requested.iter().all(|v| allowed.contains(v))
        }
        _ => allowed == requested,
    }
}

fn entitlements(
    profile: &Dictionary,
    requested: Dictionary,
    plan: &SigningPlan<'_>,
) -> Result<Dictionary> {
    let mismatch = "profile_mismatch — The saved profile lacks the required app ID, team, development or Keychain entitlement.";
    let app_id = profile
        .get(APP_ID)
        .and_then(Value::as_string)
        .ok_or(mismatch)?;
    let (prefix, bundle) = app_id.split_once('.').ok_or(mismatch)?;
    if bundle != plan.bundle
        || prefix.is_empty()
        || profile
            .get(TEAM_ID)
            .is_some_and(|v| v.as_string() != Some(plan.team))
        || profile.get(DEBUG).and_then(Value::as_boolean) != Some(true)
        || !profile
            .get(GROUPS)
            .and_then(Value::as_array)
            .is_some_and(|groups| {
                groups.iter().filter_map(Value::as_string).any(|group| {
                    group == app_id
                        || group
                            .strip_suffix(".*")
                            .is_some_and(|value| value == prefix)
                })
            })
    {
        return Err(mismatch.into());
    }
    let mut result = Dictionary::from_iter([
        (APP_ID, Value::String(app_id.into())),
        (TEAM_ID, Value::String(plan.team.into())),
        (DEBUG, Value::Boolean(true)),
        (GROUPS, Value::Array(vec![Value::String(app_id.into())])),
    ]);
    for (key, value) in requested {
        let default_group = |group: &str| {
            group == app_id
                || group == SOURCE_BUNDLE
                || group
                    .strip_suffix(&format!(".{SOURCE_BUNDLE}"))
                    .is_some_and(|old_prefix| {
                        !old_prefix.is_empty()
                            && old_prefix.bytes().all(|b| b.is_ascii_alphanumeric())
                    })
                || group == format!("$(AppIdentifierPrefix){SOURCE_BUNDLE}")
        };
        let authorized = match key.as_str() {
            APP_ID => value.as_string().is_some_and(default_group),
            TEAM_ID => value.as_string().is_some_and(|team| {
                team == plan.team
                    || team == "$(TeamIdentifierPrefix)"
                    || (!team.is_empty() && team.bytes().all(|b| b.is_ascii_alphanumeric()))
            }),
            DEBUG => value.as_boolean().is_some(),
            GROUPS => value.as_array().is_some_and(|groups| {
                groups
                    .iter()
                    .all(|group| group.as_string().is_some_and(default_group))
            }),
            _ => profile
                .get(&key)
                .is_some_and(|allowed| permits(allowed, &value)),
        };
        if !authorized {
            let safe_key = if key.len() <= 128
                && key
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
                && !plan.sensitive.iter().any(|secret| {
                    !secret.is_empty()
                        && key
                            .to_ascii_lowercase()
                            .contains(&secret.to_ascii_lowercase())
                }) {
                key.as_str()
            } else {
                "[redacted]"
            };
            return Err(format!(
                "profile_mismatch — The saved profile cannot authorize requested entitlement {safe_key}."
            ));
        }
        if !result.contains_key(&key) {
            result.insert(key, value);
        }
    }
    Ok(result)
}

fn codesign_error(output: &Output, sensitive: &[&str]) -> String {
    let exit = output
        .status
        .code()
        .map_or_else(|| "terminated by signal".into(), |code| code.to_string());
    let stderr = diagnostic(&String::from_utf8_lossy(&output.stderr), sensitive);
    format!("signing_failed — codesign exit {exit}. {stderr}")
}

fn run_codesign(command: &mut Command) -> Result<Output> {
    command
        .env("LC_ALL", "C")
        .output()
        .map_err(|_| "signing_failed — Could not launch /usr/bin/codesign.".to_owned())
}

fn requested_entitlements(app: &Path, executable: &str, sensitive: &[&str]) -> Result<Dictionary> {
    let mut requested = Dictionary::new();
    let sidecar = app.join("archived-expanded-entitlements.xcent");
    if sidecar.exists() {
        requested = Value::from_file(&sidecar)
            .ok()
            .and_then(Value::into_dictionary)
            .ok_or_else(|| {
                invalid("The app's requested entitlements are not a readable plist dictionary.")
            })?;
    }
    // An unsigned Release executable normally carries no entitlement blob. Preserve
    // requirements of signed input too, including when a sidecar is also present.
    let output = run_codesign(
        Command::new("/usr/bin/codesign")
            .args(["-d", "--entitlements", ":-"])
            .arg(app.join(executable)),
    )?;
    if !output.status.success() {
        if String::from_utf8_lossy(&output.stderr)
            .trim_end()
            .ends_with("code object is not signed at all")
        {
            return Ok(requested);
        }
        return Err(codesign_error(&output, sensitive));
    }
    if !output.stdout.is_empty() {
        let embedded = Value::from_reader_xml(output.stdout.as_slice())
            .ok()
            .and_then(Value::into_dictionary)
            .ok_or_else(|| {
                invalid("The app's embedded entitlements are not a readable plist dictionary.")
            })?;
        for (key, value) in embedded {
            if let Some(other) = requested.insert(key, value.clone())
                && other != value
            {
                return Err(invalid(
                    "Embedded entitlements disagree with the app's entitlement sidecar.",
                ));
            }
        }
    }
    Ok(requested)
}

fn for_each_child(
    root: &Path,
    mut visit: impl FnMut(&Path, fs::FileType) -> Result<()>,
) -> Result<()> {
    let error = |_| invalid("Could not inspect the staged app.");
    for entry in fs::read_dir(root).map_err(error)? {
        let entry = entry.map_err(error)?;
        visit(&entry.path(), entry.file_type().map_err(error)?)?;
    }
    Ok(())
}

fn nested_code(root: &Path, code: &mut Vec<PathBuf>) -> Result<()> {
    for_each_child(root, |path, kind| {
        if kind.is_dir() {
            match path.extension().and_then(|extension| extension.to_str()) {
                Some("app" | "appex" | "xpc" | "plugin") => {
                    return Err(invalid(
                        "Embedded apps, extensions and plugins require a separate signing plan.",
                    ));
                }
                _ => nested_code(path, code)?,
            }
        }
        if (kind.is_dir() && path.extension().is_some_and(|ext| ext == "framework"))
            || (kind.is_file() && path.extension().is_some_and(|ext| ext == "dylib"))
        {
            code.push(path.to_owned());
        }
        Ok(())
    })
}

fn pack(root: &Path, path: &Path, archive: &mut ZipWriter<File>) -> Result<()> {
    for_each_child(path, |child, kind| {
        let name = child
            .strip_prefix(root)
            .ok()
            .and_then(Path::to_str)
            .ok_or_else(|| invalid("Could not encode the staged ZIP path."))?;
        let file_error = |_| invalid("Could not read the staged app while repacking.");
        let zip_error = |_| invalid("Could not write the signed IPA.");
        let options =
            SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
        if kind.is_symlink() {
            let target = fs::read_link(child).map_err(file_error)?;
            archive
                .add_symlink(
                    name,
                    target
                        .to_str()
                        .ok_or_else(|| invalid("Invalid framework link."))?,
                    options,
                )
                .map_err(zip_error)?;
        } else if kind.is_dir() {
            archive
                .add_directory(name, options.unix_permissions(0o755))
                .map_err(zip_error)?;
            pack(root, child, archive)?;
        } else {
            let mut file = File::open(child).map_err(file_error)?;
            let mode = file.metadata().map_err(file_error)?.permissions().mode();
            archive
                .start_file(name, options.unix_permissions(0o644 | mode & 0o111))
                .map_err(zip_error)?;
            io::copy(&mut file, archive).map_err(file_error)?;
        }
        Ok(())
    })
}

pub(super) fn sign(input: &Path, expected: &str, plan: &SigningPlan<'_>) -> Result<SignedIpa> {
    let workspace = tempfile::Builder::new()
        .prefix("parrot-sign-")
        .permissions(Permissions::from_mode(0o700))
        .tempdir()
        .map_err(|_| invalid("Could not create a private signing directory."))?;
    let input = snapshot(input, expected, workspace.path())?;
    sign_snapshot(input, workspace, plan)
}

pub(super) fn sign_snapshot(
    input: NamedTempFile,
    workspace: tempfile::TempDir,
    plan: &SigningPlan<'_>,
) -> Result<SignedIpa> {
    let tree = workspace.path().join("ipa");
    extract(input.as_file(), &tree)?;
    drop(input);
    let app = tree.join(APP_PATH);
    let mut nested = Vec::new();
    nested_code(&app, &mut nested)?;
    let executable = rewrite_info(&app.join("Info.plist"), plan.bundle)?;
    let requested = requested_entitlements(&app, &executable, plan.sensitive)?;
    let allowed = plan
        .profile
        .get("Entitlements")
        .and_then(Value::as_dictionary)
        .ok_or("profile_mismatch — The saved profile has no entitlements dictionary.")?;
    let entitlements = entitlements(allowed, requested, plan)?;
    let entitlements_file = workspace.path().join("entitlements.plist");
    let stage_error =
        |_| "signing_failed — Could not stage the profile or entitlements.".to_owned();
    Value::Dictionary(entitlements)
        .to_file_xml(&entitlements_file)
        .map_err(stage_error)?;
    fs::write(app.join("embedded.mobileprovision"), plan.profile_bytes)
        .map_err(|_| "signing_failed — Could not embed the provisioning profile.".to_owned())?;

    for target in nested.iter().chain(std::iter::once(&app)) {
        let mut command = Command::new("/usr/bin/codesign");
        command.args([
            "--force",
            "--sign",
            plan.fingerprint,
            "--timestamp=none",
            "--generate-entitlement-der",
        ]);
        if target == &app {
            command.arg("--entitlements").arg(&entitlements_file);
        }
        let output = run_codesign(command.arg(target))?;
        if !output.status.success() {
            return Err(codesign_error(&output, plan.sensitive));
        }
    }
    let output = run_codesign(
        Command::new("/usr/bin/codesign")
            .args(["--verify", "--deep", "--strict"])
            .arg(&app),
    )?;
    if !output.status.success() {
        return Err(codesign_error(&output, plan.sensitive));
    }
    let file = workspace.path().join("Parrot-signed.ipa");
    let mut archive = ZipWriter::new(
        File::create(&file).map_err(|_| invalid("Could not create the signed IPA."))?,
    );
    pack(&tree, &tree, &mut archive)?;
    archive
        .finish()
        .map_err(|_| invalid("Could not finalize the signed IPA."))?;
    Ok(SignedIpa {
        _workspace: workspace,
        file,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEAM: &str = "TESTTEAM01";
    const BUNDLE: &str = "app.parrot.ParrotPhone.TESTTEAM01";

    fn fixture_plan(profile: &Dictionary) -> SigningPlan<'_> {
        SigningPlan {
            bundle: BUNDLE,
            team: TEAM,
            profile,
            profile_bytes: b"fixture profile",
            fingerprint: "-",
            sensitive: &[TEAM],
        }
    }

    fn allowed() -> Dictionary {
        Dictionary::from_iter([
            (APP_ID, Value::String(format!("OLDPREFIX.{BUNDLE}"))),
            (TEAM_ID, Value::String(TEAM.into())),
            (DEBUG, Value::Boolean(true)),
            (
                GROUPS,
                Value::Array(vec![Value::String("OLDPREFIX.*".into())]),
            ),
        ])
    }

    fn info(executable: &str, id: &str, kind: &str) -> Value {
        Value::Dictionary(Dictionary::from_iter([
            ("CFBundleExecutable", Value::String(executable.into())),
            ("CFBundleIdentifier", Value::String(id.into())),
            ("CFBundlePackageType", Value::String(kind.into())),
            (
                "UIBackgroundModes",
                Value::Array(vec![Value::String("location".into())]),
            ),
        ]))
    }

    #[test]
    fn zip_paths_reject_traversal_and_non_portable_names() {
        assert!(entry_path("Payload/ParrotPhone.app/").is_ok());
        for name in [
            "../Payload",
            "Payload/../escape",
            "/Payload",
            "C:/Payload",
            "Payload\\escape",
            "Payload//escape",
            "Payload/./escape",
            "Payload/\0bad",
        ] {
            assert!(entry_path(name).is_err(), "{name:?}");
        }
    }

    #[test]
    fn extraction_rejects_framework_link_escapes() {
        let dir = tempfile::tempdir().unwrap();
        let zip_path = dir.path().join("input.ipa");
        let mut zip = ZipWriter::new(File::create(&zip_path).unwrap());
        zip.add_symlink(
            format!("{APP_PATH}/Frameworks/Fixture.framework/escape"),
            "../../../outside",
            SimpleFileOptions::default(),
        )
        .unwrap();
        zip.finish().unwrap();
        assert!(extract(&File::open(zip_path).unwrap(), dir.path()).is_err());
        assert!(!dir.path().join("outside").exists());
    }

    #[test]
    fn entitlements_narrow_default_groups_and_check_requested_capabilities() {
        let mut allowed = allowed();
        let capability = "com.apple.security.application-groups";
        let groups = Value::Array(vec![Value::String("group.app.parrot.fixture".into())]);
        allowed.insert(capability.into(), groups.clone());
        let requested = Dictionary::from_iter([
            (
                GROUPS,
                Value::Array(vec![Value::String(format!("PREVIOUS.{SOURCE_BUNDLE}"))]),
            ),
            (capability, groups.clone()),
        ]);
        let plan = fixture_plan(&allowed);
        let signed = entitlements(&allowed, requested, &plan).unwrap();
        let id = Value::String(format!("OLDPREFIX.{BUNDLE}"));
        assert_eq!(signed.get(APP_ID), Some(&id));
        assert_eq!(signed.get(TEAM_ID), Some(&Value::String(TEAM.into())));
        assert_eq!(signed.get(DEBUG), Some(&Value::Boolean(true)));
        assert_eq!(signed.get(GROUPS), Some(&Value::Array(vec![id])));
        assert_eq!(signed.get(capability), Some(&groups));

        let unknown = "com.apple.developer.unavailable";
        let requested = Dictionary::from_iter([(unknown, Value::Boolean(true))]);
        assert!(
            entitlements(&allowed, requested, &plan)
                .unwrap_err()
                .contains(unknown)
        );
        let requested = Dictionary::from_iter([(
            GROUPS,
            Value::Array(vec![Value::String("OLDPREFIX.shared".into())]),
        )]);
        assert!(entitlements(&allowed, requested, &plan).is_err());
    }

    #[test]
    fn info_rewrite_preserves_other_keys_and_rejects_wrong_app() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("Info.plist");
        fs::write(dir.path().join("ParrotPhone"), b"fixture").unwrap();
        let original = info("ParrotPhone", SOURCE_BUNDLE, "APPL");
        original.to_file_xml(&path).unwrap();
        assert_eq!(rewrite_info(&path, BUNDLE).unwrap(), "ParrotPhone");
        let mut expected = original.into_dictionary().unwrap();
        expected.insert("CFBundleIdentifier".into(), BUNDLE.into());
        assert_eq!(
            Value::from_file(&path).unwrap(),
            Value::Dictionary(expected)
        );
        assert!(rewrite_info(&path, BUNDLE).is_err());
    }

    #[test]
    fn signs_and_repacks_a_two_bundle_fixture() {
        // The fixture uses an ad-hoc identity and local test binaries, so it needs
        // neither account access nor a persistent keychain item.
        let dir = tempfile::tempdir().unwrap();
        let tree = dir.path().join("source");
        let app = tree.join(APP_PATH);
        let framework = app.join("Frameworks/Fixture.framework");
        fs::create_dir_all(&framework).unwrap();
        fs::copy("/usr/bin/true", app.join("ParrotPhone")).unwrap();
        fs::copy("/usr/bin/true", framework.join("Fixture")).unwrap();
        info("ParrotPhone", SOURCE_BUNDLE, "APPL")
            .to_file_xml(app.join("Info.plist"))
            .unwrap();
        info("Fixture", "app.parrot.fixture", "FMWK")
            .to_file_xml(framework.join("Info.plist"))
            .unwrap();
        let input = dir.path().join("unsigned.ipa");
        let mut archive = ZipWriter::new(File::create(&input).unwrap());
        pack(&tree, &tree, &mut archive).unwrap();
        archive.finish().unwrap();
        let bytes = fs::read(&input).unwrap();
        let hash = format!("{:x}", Sha256::digest(&bytes));
        let profile = Dictionary::from_iter([("Entitlements", Value::Dictionary(allowed()))]);
        let signed = sign(&input, &hash, &fixture_plan(&profile)).unwrap();
        let unpacked = dir.path().join("signed");
        extract(&File::open(signed.path()).unwrap(), &unpacked).unwrap();
        let app = unpacked.join(APP_PATH);
        let output = run_codesign(
            Command::new("/usr/bin/codesign")
                .args(["--verify", "--deep", "--strict"])
                .arg(&app),
        )
        .unwrap();
        assert!(
            output.status.success(),
            "{}",
            codesign_error(&output, &[TEAM])
        );
        assert_eq!(
            fs::read(app.join("embedded.mobileprovision")).unwrap(),
            b"fixture profile"
        );
        assert_eq!(fs::read(input).unwrap(), bytes);
    }
}
