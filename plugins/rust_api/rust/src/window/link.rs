use crate::frb_generated::StreamSink;
use flutter_rust_bridge::for_generated::SseCodec;
use std::sync::{Mutex, MutexGuard};

struct Links {
    sink: Option<StreamSink<String, SseCodec>>,
    pending: Vec<String>,
    seeded: bool,
}

static LINKS: Mutex<Links> = Mutex::new(Links {
    sink: None,
    pending: Vec::new(),
    seeded: false,
});

fn lock() -> MutexGuard<'static, Links> {
    LINKS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub fn listen(sink: StreamSink<String, SseCodec>) {
    {
        let mut links = lock();
        if !links.seeded {
            links.seeded = true;
            #[cfg(any(windows, target_os = "linux"))]
            {
                let launch = launch_links(std::env::args_os().skip(1));
                links.pending.splice(0..0, launch);
            }
        }
        let pending = std::mem::take(&mut links.pending);
        links.pending = deliver(&sink, pending);
        links.sink = Some(sink);
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    super::observe_links();
}

// A link no listener takes waits for the next one rather than being dropped.
#[cfg_attr(
    not(any(target_os = "linux", target_os = "macos", windows)),
    allow(dead_code)
)]
pub(super) fn push(link: String) {
    let mut links = lock();
    let undelivered = match &links.sink {
        Some(sink) => deliver(sink, vec![link]),
        None => vec![link],
    };
    links.pending.extend(undelivered);
}

fn deliver(sink: &StreamSink<String, SseCodec>, links: Vec<String>) -> Vec<String> {
    let mut links = links.into_iter();
    while let Some(link) = links.next() {
        if sink.add(link.clone()).is_err() {
            return std::iter::once(link).chain(links).collect();
        }
    }
    Vec::new()
}

#[cfg(any(windows, target_os = "linux", test))]
pub(super) fn launch_links(arguments: impl Iterator<Item = std::ffi::OsString>) -> Vec<String> {
    arguments
        .filter_map(|argument| argument.into_string().ok())
        .filter_map(|argument| {
            if argument.contains("://") {
                return Some(argument);
            }
            let path = std::path::Path::new(&argument);
            let extension = path.extension()?.to_str()?;
            if !extension.eq_ignore_ascii_case("npvt")
                && !extension.eq_ignore_ascii_case("npvs")
            {
                return None;
            }
            Some(file_uri(path))
        })
        .collect()
}

#[cfg(any(windows, target_os = "linux", test))]
fn file_uri(path: &std::path::Path) -> String {
    let absolute = path.canonicalize().unwrap_or_else(|_| {
        if path.is_absolute() {
            path.to_path_buf()
        } else {
            std::env::current_dir()
                .unwrap_or_default()
                .join(path)
        }
    });
    #[cfg(windows)]
    let path = absolute
        .to_string_lossy()
        .trim_start_matches(r"\\?\")
        .replace('\\', "/");
    #[cfg(not(windows))]
    let path = absolute.to_string_lossy().into_owned();
    let mut encoded = String::new();
    for byte in path.as_bytes() {
        if byte.is_ascii_alphanumeric() || b"/-_.~:".contains(byte) {
            encoded.push(char::from(*byte));
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    #[cfg(windows)]
    let prefix = "file:///";
    #[cfg(not(windows))]
    let prefix = "file://";
    format!("{prefix}{encoded}")
}

#[cfg(test)]
mod tests {
    use super::launch_links;
    use std::ffi::OsString;

    #[test]
    fn launch_arguments_include_url_and_npvt_files() {
        let arguments = [
            "--clear-stale-proxy",
            "clash://install-config?url=x",
            "a.yaml",
            "/tmp/a profile.npvt",
        ]
        .map(OsString::from)
        .into_iter();
        let links = launch_links(arguments);
        assert_eq!(links[0], "clash://install-config?url=x");
        #[cfg(not(windows))]
        assert_eq!(links[1], "file:///tmp/a%20profile.npvt");
    }
}
