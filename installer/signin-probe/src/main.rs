use parrot_signin_probe::auth;

use auth::{Failure, ProbeError, sign_in};
use isideload::dev::teams::TeamsApi;
use std::{
    io::{self, Write},
    process::ExitCode,
};
use zeroize::Zeroizing;

fn safe_team_field(value: Option<&str>, email: &str, ids: &[&str]) -> String {
    let Some(value) = value else {
        return "Unknown".into();
    };
    let mut value = Zeroizing::new(
        value
            .chars()
            .filter(|character| !character.is_control())
            .collect::<String>(),
    );
    let lower = Zeroizing::new(value.to_ascii_lowercase());
    if lower.contains(email)
        || ids
            .iter()
            .any(|id| !id.is_empty() && lower.contains(&id.to_ascii_lowercase()))
        || value.contains('@')
    {
        return "[redacted]".into();
    }
    std::mem::take(&mut *value)
}

fn masked_team_id(id: &str) -> String {
    if id.len() <= 4 || !id.bytes().all(|byte| byte.is_ascii_alphanumeric()) {
        return "…".into();
    }
    format!("{}…{}", &id[..2], &id[id.len() - 2..])
}

async fn run() -> Result<(), ProbeError> {
    auth::initialize_tls()?;
    let (mut session, redaction_email) = sign_in().await?;
    let teams = session
        .list_teams()
        .await
        .map_err(|error| ProbeError::from_report(error, false, false, &[&redaction_email]))?;
    let ids: Vec<_> = teams.iter().map(|team| team.team_id.as_str()).collect();

    let mut stdout = io::stdout().lock();
    writeln!(stdout, "Team name\tType\tTeam ID").map_err(|_| Failure::Other)?;
    for team in &teams {
        writeln!(
            stdout,
            "{}\t{}\t{}",
            safe_team_field(team.name.as_deref(), &redaction_email, &ids),
            safe_team_field(team.r#type.as_deref(), &redaction_email, &ids),
            masked_team_id(&team.team_id),
        )
        .map_err(|_| Failure::Other)?;
    }
    stdout.flush().map_err(|_| Failure::Other)?;
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    // Keep dependency panic messages out of diagnostics, even with RUST_BACKTRACE set.
    std::panic::set_hook(Box::new(|_| eprintln!("{}", Failure::Other)));
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            error.print(true);
            ExitCode::FAILURE
        }
    }
}
