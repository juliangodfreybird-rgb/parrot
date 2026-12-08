#[tokio::main(flavor = "current_thread")]
async fn main() -> std::process::ExitCode {
    parrot_signin_probe::provision::entry().await
}
