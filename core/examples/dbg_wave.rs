//! Dev: which seed combinations does the rotor accept?  cargo run --example dbg_wave -- "<seeds>" ...
use ymusic_core::ffi::YmClient;

#[tokio::main]
async fn main() {
    let c = YmClient::new(std::env::var("YM_TOKEN").unwrap_or_default()).expect("client");
    for seeds in std::env::args().skip(1) {
        match c.wave_tracks(seeds.clone(), vec![], None).await {
            Ok(batch) => {
                let preview = batch
                    .tracks
                    .iter()
                    .take(3)
                    .map(|t| {
                        let artist = t.artists.first().map(|a| a.name.as_str()).unwrap_or("");
                        format!("{} — {artist}", t.title)
                    })
                    .collect::<Vec<_>>()
                    .join("; ");
                println!("{seeds:60} ok {} | {preview}", batch.tracks.len());
            }
            Err(e) => println!("{seeds:60} ERR {e}"),
        }
    }
}
