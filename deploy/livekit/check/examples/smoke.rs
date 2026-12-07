use anyhow::{Result, ensure};
use kowrk_livekit_check::LiveKit;

#[tokio::main]
async fn main() -> Result<()> {
    let kit = LiveKit::from_env()?.expect("configure LIVEKIT_* for smoke test");
    let room = format!(
        "kowrk-smoke-{}",
        std::time::SystemTime::UNIX_EPOCH.elapsed()?.as_nanos()
    );
    ensure!(!kit.active(&room).await?);
    ensure!(kit.join(&room, "alice", "Alice", 2, false).await?.is_none());
    ensure!(!kit.active(&room).await?);
    let (first, second) = tokio::join!(
        kit.join(&room, "alice", "Alice", 2, true),
        kit.join(&room, "bob", "Bob", 2, true)
    );
    ensure!(first?.is_some());
    ensure!(second?.is_some());
    ensure!(kit.active(&room).await?);
    ensure!(
        kit.join(&room, "charlie", "Charlie", 2, false)
            .await?
            .is_some()
    );
    kit.delete(&room).await?;
    assert!(!kit.active(&room).await?);
    kit.delete(&room).await?;
    println!("PASS: absent lookup, concurrent start, existing join, idempotent room deletion");
    Ok(())
}
