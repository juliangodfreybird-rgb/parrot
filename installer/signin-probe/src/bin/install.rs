// Keep the network heartbeat running while the main task waits for stdin.
#[tokio::main(flavor = "multi_thread", worker_threads = 1)]
async fn main() -> std::process::ExitCode {
    parrot_signin_probe::install::entry().await
}
