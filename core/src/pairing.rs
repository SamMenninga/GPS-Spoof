//! Pairing without a computer. From iOS 27 the phone can pair with a host that
//! advertises itself over Bonjour. Swift does the advertising, this side answers.

use std::sync::{Arc, Mutex};

use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use serde_json::{Map, Value, json};
use tokio::{net::TcpListener, sync::Notify};

use crate::error::{Error, Result};

struct Pending {
    listener: TcpListener,
    info: PairableHostInfo,
    file: RpPairingFile,
}

static PENDING: Mutex<Option<Pending>> = Mutex::new(None);
static CANCEL: Mutex<Option<Arc<Notify>>> = Mutex::new(None);

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

pub async fn begin(name: &str) -> Result<Value> {
    cancel();
    let failed = |e: std::io::Error| Error::new("pairing", format!("Could not listen: {e}"));
    let listener = TcpListener::bind(("0.0.0.0", 0)).await.map_err(failed)?;
    let port = listener.local_addr().map_err(failed)?.port();
    let file = RpPairingFile::generate(name);
    let mut info = PairableHostInfo::generate(name, "Mac17,7");
    info.allows_pinless_pairing = true;

    let txt: Map<String, Value> = info
        .mdns_txt_records(file.identifier())
        .into_iter()
        .map(|(key, value)| (key, Value::String(value)))
        .collect();
    let reply = json!({ "port": port, "identifier": file.identifier(), "txt": txt });
    *lock(&CANCEL) = Some(Arc::new(Notify::new()));
    *lock(&PENDING) = Some(Pending {
        listener,
        info,
        file,
    });
    Ok(reply)
}

pub async fn wait(output_path: &str) -> Result<Value> {
    let pending = lock(&PENDING).take();
    let cancelled = lock(&CANCEL).clone();
    let (Some(mut pending), Some(cancelled)) = (pending, cancelled) else {
        return Err(Error::new("cancelled", "Pairing was cancelled."));
    };

    let accept = async {
        let (stream, _) = pending
            .listener
            .accept()
            .await
            .map_err(|e| Error::new("pairing", format!("Pairing failed: {e}")))?;
        let mut host = PairableHost::new(RpPairingSocket::new_device(stream), pending.info);
        host.accept(&mut pending.file, |_| async {})
            .await
            .map_err(|e| Error::new("pairing", Error::device("Pairing failed", e).message))
    };
    let device = tokio::select! {
        device = accept => device?,
        _ = cancelled.notified() => return Err(Error::new("cancelled", "Pairing was cancelled.")),
    };
    std::fs::write(output_path, pending.file.to_bytes())
        .map_err(|e| Error::new("pairing", format!("Could not save the pairing: {e}")))?;
    Ok(json!({ "name": device.name, "model": device.model }))
}

pub fn cancel() {
    lock(&PENDING).take();
    if let Some(cancelled) = lock(&CANCEL).take() {
        // notify_one also covers a wait that has not started yet.
        cancelled.notify_one();
    }
}
