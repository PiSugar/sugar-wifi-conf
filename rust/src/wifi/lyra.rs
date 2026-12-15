//! Luckfox Buildroot ifupdown loads /etc/wpa_supplicant.conf into /run.
use std::{
    fs,
    io::{self, Write},
    path::Path,
    process::Command,
};
use tokio::sync::Mutex;

const RUNTIME: &str = "/run/wpa_supplicant/wpa_supplicant.conf";
const BOOT: &str = "/etc/wpa_supplicant.conf";
const BEGIN: &str = "# BEGIN sugar-wifi-conf";
const END: &str = "# END sugar-wifi-conf";
static CONFIG_LOCK: Mutex<()> = Mutex::const_new(());

pub fn detected() -> bool {
    fs::read("/proc/device-tree/model")
        .is_ok_and(|m| m.strip_suffix(&[0]).unwrap_or(&m) == b"Luckfox Lyra Zero W")
        && Path::new("/etc/network/if-pre-up.d/wpa-conf.sh").exists()
}

fn config_with_network(old: &str, ssid: &str, password: &str) -> io::Result<String> {
    if ssid.is_empty() || ssid.len() > 32 {
        return Err(io::Error::other("SSID must contain 1 to 32 bytes"));
    }
    let security = if password.is_empty() {
        "key_mgmt=NONE".into()
    } else if password.len() == 64 && password.bytes().all(|b| b.is_ascii_hexdigit()) {
        format!("psk={password}")
    } else if (8..=63).contains(&password.len()) && !password.chars().any(char::is_control) {
        format!("psk=\"{password}\"")
    } else {
        return Err(io::Error::other(
            "Invalid WPA passphrase length or characters",
        ));
    };

    let mut config = String::new();
    let mut managed = false;
    for line in old.lines() {
        match line {
            BEGIN if !managed => managed = true,
            END if managed => managed = false,
            BEGIN | END => return Err(io::Error::other("Invalid sugar-wifi-conf markers")),
            _ if !managed => {
                config.push_str(line);
                config.push('\n');
            }
            _ => {}
        }
    }
    if managed {
        return Err(io::Error::other("Unclosed sugar-wifi-conf section"));
    }
    let ssid_hex: String = ssid.bytes().map(|b| format!("{b:02x}")).collect();
    config.push_str(&format!("{BEGIN}\nnetwork={{\n\tssid={ssid_hex}\n\t{security}\n\tscan_ssid=1\n\tpriority=2147483647\n}}\n{END}\n"));
    Ok(config)
}

fn replace(path: &Path, text: &str) -> io::Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
    file.write_all(text.as_bytes())?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

fn reconfigure() -> io::Result<()> {
    let out = Command::new("wpa_cli")
        .args(["-i", "wlan0", "reconfigure"])
        .output()?;
    if out.status.success() && out.stdout.trim_ascii() == b"OK" {
        Ok(())
    } else {
        Err(io::Error::other("wpa_cli reconfigure failed"))
    }
}

fn configure(ssid: &str, password: &str) -> io::Result<()> {
    let runtime = fs::canonicalize(RUNTIME)?;
    let boot = fs::canonicalize(BOOT)?;
    let old = fs::read_to_string(&runtime)?;
    let active_config = config_with_network(&old, ssid, password)?;
    let boot_config = config_with_network(&fs::read_to_string(&boot)?, ssid, password)?;
    replace(&runtime, &active_config)?;
    let result = reconfigure().and_then(|()| {
        if runtime != boot {
            replace(&boot, &boot_config)?;
        }
        Ok(())
    });
    if result.is_err() {
        replace(&runtime, &old)?;
        reconfigure()?;
    }
    result
}

pub async fn set_wifi(ssid: &str, password: &str) -> String {
    let _guard = CONFIG_LOCK.lock().await;
    match configure(ssid, password) {
        Ok(()) => "OK. Wi-Fi configuration applied.".into(),
        Err(err) => format!("Wi-Fi configuration failed: {err}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn updates_managed_profile_and_preserves_firmware_networks() {
        let original = "ctrl_interface=/run/wpa_supplicant\nnetwork={\n\tssid=\"factory\"\n}\n";
        let first = config_with_network(original, "热点", "test pass").unwrap();
        let second = config_with_network(&first, "test", "").unwrap();
        assert_eq!(second, config_with_network(original, "test", "").unwrap());
        assert!(second.starts_with(original));
        assert!(second.contains("ssid=74657374\n\tkey_mgmt=NONE"));
        assert!(config_with_network(original, "test", "password\n}").is_err());
    }
}
