use hbb_common::{
    socket_client::{self, IsResolvedSocketAddr},
    tokio::net::ToSocketAddrs,
    udp::FramedSocket,
    IntoTargetAddr, ResultType, Stream, TargetAddr,
};
use std::net::{IpAddr, SocketAddr};

pub const LAN_OR_RELAY: bool = cfg!(any(target_os = "windows", target_os = "android"));

pub const PRODUCT_NAME: &str = "ZeroFrame";
pub const PRODUCT_DISPLAY_NAME: &str = "零帧远控";
pub const PRODUCT_VERSION: &str = "1.3.26";
pub const PRODUCT_PROTOCOL: &str = "remoteplay/1";
pub const BUILTIN_RENDEZVOUS_SERVER: &str = "zf.lbwnb450.xyz:21116";
pub const BUILTIN_RELAY_SERVER: &str = "zf.lbwnb450.xyz:21117";
const LEGACY_BUILTIN_RELAY_SERVER: &str = "8.163.47.66:21117";

pub fn is_builtin_relay_server(relay: &str) -> bool {
    relay == BUILTIN_RELAY_SERVER || relay == LEGACY_BUILTIN_RELAY_SERVER
}
pub const BUILTIN_DIRECTORY_PORT: u16 = 21114;
pub const BUILTIN_SERVER_KEY: &str = "vVN5gUQgdlEzmYm81aHBT85NozvaUwKootRNXefr0t8=";
pub const BUILTIN_API_SERVER: &str = "";

pub const OPTION_ACCOUNT_NAME: &str = "remoteplay-account";
pub const OPTION_ACCOUNT_TOKEN: &str = "remoteplay-account-token";
pub const OPTION_DIRECTORY_TOKEN: &str = "remoteplay-directory-token";
pub const OPTION_CUSTOM_PASSWORD: &str = "remoteplay-custom-password";
pub const OPTION_CUSTOM_PASSWORD_EXPIRES: &str = "remoteplay-custom-password-expires";
pub const OPTION_DEVICE_ID_LEASE: &str = "remoteplay-device-id-lease";
pub const DEVICE_ID_EXPIRED: &str = "The device ID has expired";
pub const PENDING_CREDENTIAL_PREFIX: &str = "pending-connect-credential:";
pub const ACCOUNT_PEERS_PREFIX: &str = "remoteplay-account-peers:";

pub const LOGIN_MSG_HOST_NOT_SIGNED_IN: &str = "Peer is not signed in to an account";
pub const LOGIN_MSG_CLIENT_NOT_SIGNED_IN: &str = "Please sign in to your account first";
pub const LOGIN_MSG_ACCOUNT_MISMATCH: &str = "Only devices signed in to the same account can connect";
pub const LOGIN_MSG_ACCOUNT_VERIFY_FAILED: &str = "Account verification failed, please sign in again";
pub const LOGIN_MSG_CUSTOM_PASSWORD_NOT_SET: &str = "Host has not set a custom password";
pub const LOGIN_MSG_CUSTOM_PASSWORD_EXPIRED: &str = "Custom password has expired";
pub const LOGIN_MSG_CUSTOM_PASSWORD_WRONG: &str = "Incorrect custom password";

pub fn is_locked_server_option(key: &str) -> bool {
    matches!(
        key,
        "custom-rendezvous-server" | "relay-server" | "key" | "api-server"
    )
}

pub fn apply_builtin_server_config() {
    use base::config::keys::OPTION_CUSTOM_RENDEZVOUS_SERVER;
    use hbb_common::config::Config;

    if !LAN_OR_RELAY {
        return;
    }
    let mut current = Config::get_options();
    let desired = [
        (OPTION_CUSTOM_RENDEZVOUS_SERVER, BUILTIN_RENDEZVOUS_SERVER),
        ("relay-server", BUILTIN_RELAY_SERVER),
        ("key", BUILTIN_SERVER_KEY),
        ("api-server", BUILTIN_API_SERVER),
    ];
    let mut changed = false;
    for (k, v) in desired {
        if current.get(k).map(String::as_str) != Some(v) {
            current.insert(k.to_owned(), v.to_owned());
            changed = true;
        }
    }
    if changed {
        Config::set_options(current);
        crate::rendezvous_mediator::RendezvousMediator::restart();
    }
    if BUILTIN_API_SERVER.is_empty() {
        use hbb_common::config::LocalConfig;
        let stale = LocalConfig::get_option("access_token");
        if !stale.trim().is_empty() {
            if LocalConfig::get_option(OPTION_ACCOUNT_TOKEN).trim().is_empty() {
                LocalConfig::set_option(OPTION_ACCOUNT_TOKEN.to_owned(), stale);
            }
            LocalConfig::set_option("access_token".to_owned(), String::new());
        }
    }
}

pub fn hash_custom_password(password: &str) -> String {
    use hbb_common::sha2::{Digest, Sha256};

    let trimmed = password.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if let Some(existing) = trimmed.strip_prefix("sha256:") {
        if existing.len() == 64 && existing.bytes().all(|b| b.is_ascii_hexdigit()) {
            return trimmed.to_owned();
        }
    }
    let mut hasher = Sha256::new();
    hasher.update(b"remoteplay-custom-pwd-v1:");
    hasher.update(trimmed.as_bytes());
    format!("sha256:{}", hex::encode(hasher.finalize()))
}

pub fn is_expired(expires_raw: &str, now_secs: u64) -> bool {
    match expires_raw.trim().parse::<u64>() {
        Ok(0) | Err(_) => false,
        Ok(ts) => now_secs > ts,
    }
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn verify_custom_password_at(
    input: &str,
    stored_hash: &str,
    expires_raw: &str,
    now_secs: u64,
) -> Result<(), &'static str> {
    let stored = stored_hash.trim();
    if stored.is_empty() {
        return Err(LOGIN_MSG_CUSTOM_PASSWORD_NOT_SET);
    }
    if is_expired(expires_raw, now_secs) {
        return Err(LOGIN_MSG_CUSTOM_PASSWORD_EXPIRED);
    }
    let candidate = hash_custom_password(input);
    let expected = hash_custom_password(stored);
    if !candidate.is_empty() && ct_eq(candidate.as_bytes(), expected.as_bytes()) {
        Ok(())
    } else {
        Err(LOGIN_MSG_CUSTOM_PASSWORD_WRONG)
    }
}

pub fn take_pending_connect_credential(peer_id: &str) -> (bool, String) {
    use hbb_common::config::LocalConfig;

    let key = format!("{PENDING_CREDENTIAL_PREFIX}{}", peer_id.trim());
    let raw = LocalConfig::get_option(&key);
    if raw.trim().is_empty() {
        return (false, String::new());
    }
    let Ok(json) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return (false, String::new());
    };
    let kind = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let value = json
        .get("value")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_owned();
    match kind {
        "device-id" => {
            LocalConfig::set_option(key, String::new());
            (true, String::new())
        }
        "password" => {
            LocalConfig::set_option(key, String::new());
            (false, value)
        }
        _ => (false, String::new()),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemotePlayAuthResult {
    AuthorizedDirect,
    RequireHostConsent,
    Rejected(&'static str),
}

fn now_unix_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn evaluate_custom_password_or_consent(
    request_device_id_approval: bool,
    custom_password: &str,
    stored_hash: &str,
    expires_raw: &str,
    now_secs: u64,
) -> Option<RemotePlayAuthResult> {
    if !custom_password.trim().is_empty() {
        return Some(
            match verify_custom_password_at(custom_password, stored_hash, expires_raw, now_secs) {
                Ok(()) => RemotePlayAuthResult::AuthorizedDirect,
                Err(err) => RemotePlayAuthResult::Rejected(err),
            },
        );
    }
    if request_device_id_approval {
        return Some(RemotePlayAuthResult::RequireHostConsent);
    }
    None
}

pub async fn evaluate_login_auth(
    peer_id: &str,
    account_name: &str,
    account_token: &str,
    request_device_id_approval: bool,
    custom_password: &str,
) -> RemotePlayAuthResult {
    use hbb_common::config::Config;

    if !device_id_active() {
        return RemotePlayAuthResult::Rejected(DEVICE_ID_EXPIRED);
    }
    let now = now_unix_secs();
    let stored = Config::get_option(OPTION_CUSTOM_PASSWORD);
    let expires = Config::get_option(OPTION_CUSTOM_PASSWORD_EXPIRES);
    if let Some(decision) = evaluate_custom_password_or_consent(
        request_device_id_approval,
        custom_password,
        &stored,
        &expires,
        now,
    ) {
        return decision;
    }

    match verify_same_account(peer_id, account_name, account_token).await {
        Ok(()) => RemotePlayAuthResult::AuthorizedDirect,
        Err(err) => RemotePlayAuthResult::Rejected(err),
    }
}

pub fn valid_device_id(id: &str) -> bool {
    id.len() == 8 && id.bytes().all(|digit| digit.is_ascii_digit())
}

fn parse_device_id_setting(value: &str) -> Option<(&str, u64)> {
    let (id, expiry) = value.split_once(':')?;
    if !valid_device_id(id) {
        return None;
    }
    Some((id, expiry.parse().ok()?))
}

fn device_id_active_at(setting: &str, id: &str, now: u64) -> bool {
    setting.is_empty()
        || matches!(parse_device_id_setting(setting), Some((expected, expiry))
            if id == expected && (expiry == 0 || now < expiry))
}

pub fn device_id_active() -> bool {
    use hbb_common::config::Config;
    !LAN_OR_RELAY || device_id_active_at(
        &Config::get_option(OPTION_DEVICE_ID_LEASE), &Config::get_id(), now_unix_secs(),
    )
}

pub fn initialize_device_id() {
    use hbb_common::config::Config;
    let value = Config::get_option(OPTION_DEVICE_ID_LEASE);
    let id = Config::get_id();
    if let Some((configured, _)) = parse_device_id_setting(&value) {
        if configured != id {
            Config::set_key_confirmed(false);
            Config::set_id(configured);
        }
    } else if !valid_device_id(&id) {
        regenerate_default_device_id();
    }
}

pub fn regenerate_default_device_id() {
    use hbb_common::{config::Config, rand::Rng};
    let next = hbb_common::rand::thread_rng().gen_range(10_000_000u32..100_000_000);
    Config::set_key_confirmed(false);
    Config::set_id(&next.to_string());
}

pub async fn set_device_id_setting(value: &str) -> &'static str {
    use hbb_common::{config::Config, protobuf::Message, rendezvous_proto::*};

    use std::sync::atomic::{AtomicBool, Ordering};
    static CHANGING: AtomicBool = AtomicBool::new(false);
    if CHANGING.swap(true, Ordering::AcqRel) {
        return "Device ID update in progress";
    }
    struct ClearChanging;
    impl Drop for ClearChanging {
        fn drop(&mut self) {
            CHANGING.store(false, Ordering::Release);
        }
    }
    let _guard = ClearChanging;
    let Some((id, deadline)) = parse_device_id_setting(value) else {
        return "Device ID must contain eight digits";
    };
    if deadline != 0 && deadline <= now_unix_secs() {
        return "Choose an expiry time in the future";
    }
    let changed = Config::get_id() != id;
    if changed {
        let Some(host) = private_rendezvous_server() else {
            return "Failed to connect to rendezvous server";
        };
        let mut request = RendezvousMessage::new();
        request.set_register_pk(RegisterPk {
            id: rendezvous_device_id(id),
            uuid: hbb_common::get_uuid().into(),
            pk: Config::get_key_pair().1.into(),
            ..Default::default()
        });
        let mut claimed = false;
        for attempt in 0..3 {
            let Ok((mut socket, server)) = new_udp_for_attempt(&host, 1400, attempt).await else {
                continue;
            };
            if socket.send(&request, server.clone()).await.is_err() {
                continue;
            }
            let Some(Ok((bytes, from))) = socket.next_timeout(1600).await else {
                continue;
            };
            if !matches!((&from, &server), (TargetAddr::Ip(from), TargetAddr::Ip(server)) if from == server) {
                continue;
            }
            let Ok(response) = RendezvousMessage::parse_from_bytes(&bytes) else {
                continue;
            };
            if let Some(rendezvous_message::Union::RegisterPkResponse(reply)) = response.union {
                match reply.result.enum_value() {
                    Ok(register_pk_response::Result::OK) => {
                        claimed = true;
                        break;
                    }
                    Ok(register_pk_response::Result::UUID_MISMATCH | register_pk_response::Result::ID_EXISTS) => {
                        return "Device ID is already in use";
                    }
                    Ok(register_pk_response::Result::TOO_FREQUENT) => return "Too frequent",
                    _ => return "Server did not accept the device ID",
                }
            }
        }
        if !claimed {
            return "Failed to connect to rendezvous server";
        }
    }
    Config::set_option(OPTION_DEVICE_ID_LEASE.to_owned(), value.to_owned());
    if changed {
        Config::set_id(id);
        Config::set_key_confirmed(false);
    }
    crate::rendezvous_mediator::RendezvousMediator::restart();
    ""
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeviceKind {
    Mobile,
    Desktop,
    Unknown,
}

pub fn classify_platform(platform: &str) -> DeviceKind {
    match platform.trim().to_ascii_lowercase().as_str() {
        "android" | "ios" => DeviceKind::Mobile,
        "windows" | "mac os" | "macos" | "linux" => DeviceKind::Desktop,
        _ => DeviceKind::Unknown,
    }
}

pub fn is_mobile_controlling_desktop(controller_platform: &str, controlled_platform: &str) -> bool {
    classify_platform(controller_platform) == DeviceKind::Mobile
        && classify_platform(controlled_platform) == DeviceKind::Desktop
}

pub fn normalize_account(name: &str) -> Option<String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_ascii_lowercase())
    }
}

pub fn extract_user_info_account(raw: &str) -> Option<String> {
    let value: serde_json::Value = serde_json::from_str(raw).ok()?;
    value
        .get("name")
        .and_then(|v| v.as_str())
        .and_then(normalize_account)
}

pub fn hash_account_credential(account: &str, secret: &str) -> String {
    use hbb_common::sha2::{Digest, Sha256};

    let Some(norm_account) = normalize_account(account) else {
        return String::new();
    };
    let trimmed = secret.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if let Some(existing) = trimmed.strip_prefix("sha256:") {
        if existing.len() == 64 && existing.bytes().all(|b| b.is_ascii_hexdigit()) {
            return trimmed.to_owned();
        }
    }
    let mut hasher = Sha256::new();
    hasher.update(b"remoteplay-account-v1:");
    hasher.update(norm_account.as_bytes());
    hasher.update(b":");
    hasher.update(trimmed.as_bytes());
    format!("sha256:{}", hex::encode(hasher.finalize()))
}

pub fn local_client_account() -> (String, String) {
    use hbb_common::config::{Config, LocalConfig};

    let account = extract_user_info_account(&LocalConfig::get_option("user_info"))
        .or_else(|| normalize_account(&Config::get_option(OPTION_ACCOUNT_NAME)))
        .unwrap_or_default();
    let raw_token = {
        let local = LocalConfig::get_option(OPTION_ACCOUNT_TOKEN);
        let trimmed = local.trim();
        if !trimmed.is_empty() {
            trimmed.to_owned()
        } else {
            Config::get_option(OPTION_ACCOUNT_TOKEN).trim().to_owned()
        }
    };
    let token = hash_account_credential(&account, &raw_token);
    (account, token)
}

pub fn host_account_name() -> Option<String> {
    use hbb_common::config::{Config, LocalConfig};

    normalize_account(&Config::get_option(OPTION_ACCOUNT_NAME))
        .or_else(|| extract_user_info_account(&LocalConfig::get_option("user_info")))
}

pub fn host_account_token(host_account: &str) -> Option<String> {
    use hbb_common::config::{Config, LocalConfig};

    let raw = {
        let cfg = Config::get_option(OPTION_ACCOUNT_TOKEN);
        if !cfg.trim().is_empty() {
            cfg
        } else {
            LocalConfig::get_option(OPTION_ACCOUNT_TOKEN)
        }
    };
    let hashed = hash_account_credential(host_account, &raw);
    if hashed.is_empty() {
        None
    } else {
        Some(hashed)
    }
}

pub fn account_discovery_tag() -> Option<String> {
    use hbb_common::sha2::{Digest, Sha256};

    let (account, token) = local_client_account();
    let (account, token) = if !account.is_empty() && !token.is_empty() {
        (account, token)
    } else {
        let acc = host_account_name()?;
        let tok = host_account_token(&acc)?;
        (acc, tok)
    };
    let mut hasher = Sha256::new();
    hasher.update(b"remoteplay-acc-disc-v1:");
    hasher.update(account.as_bytes());
    hasher.update(b":");
    hasher.update(token.as_bytes());
    Some(hex::encode(&hasher.finalize()[..8]))
}

pub fn format_discovery_pong_cmd(base: &str, tag: Option<&str>) -> String {
    match tag {
        Some(t) if !t.is_empty() => format!("{base}|{t}"),
        _ => base.to_owned(),
    }
}

pub fn parse_discovery_pong_cmd(cmd: &str, base: &str, local_tag: Option<&str>) -> (bool, bool) {
    if cmd == base {
        return (true, false);
    }
    if let Some(remote_tag) = cmd.strip_prefix(&format!("{base}|")) {
        let same = local_tag.is_some_and(|local| {
            !local.is_empty() && ct_eq(local.as_bytes(), remote_tag.as_bytes())
        });
        return (true, same);
    }
    (false, false)
}

pub fn record_same_account_peer(
    id: &str,
    hostname: &str,
    username: &str,
    platform: &str,
) {
    use hbb_common::config::LocalConfig;

    let (account, _) = local_client_account();
    let Some(account) = normalize_account(&account).or_else(host_account_name) else {
        return;
    };
    let key = format!("{ACCOUNT_PEERS_PREFIX}{account}");
    let mut entries: Vec<serde_json::Value> =
        serde_json::from_str(&LocalConfig::get_option(&key)).unwrap_or_default();
    entries.retain(|item| item.get("id").and_then(|v| v.as_str()) != Some(id));
    entries.insert(
        0,
        serde_json::json!({
            "id": id,
            "hostname": hostname,
            "username": username,
            "platform": platform,
            "online": true,
        }),
    );
    if entries.len() > 64 {
        entries.truncate(64);
    }
    if let Ok(raw) = serde_json::to_string(&entries) {
        LocalConfig::set_option(key, raw);
    }
}

pub fn verify_same_account_local(
    host_account: &str,
    host_secret: &str,
    client_account: &str,
    client_secret: &str,
) -> Result<(), &'static str> {
    let Some(host_acc) = normalize_account(host_account) else {
        return Err(LOGIN_MSG_HOST_NOT_SIGNED_IN);
    };
    let host_hash = hash_account_credential(&host_acc, host_secret);
    if host_hash.is_empty() {
        return Err(LOGIN_MSG_HOST_NOT_SIGNED_IN);
    }
    let Some(req_acc) = normalize_account(client_account) else {
        return Err(LOGIN_MSG_CLIENT_NOT_SIGNED_IN);
    };
    let req_hash = hash_account_credential(&req_acc, client_secret);
    if req_hash.is_empty() {
        return Err(LOGIN_MSG_CLIENT_NOT_SIGNED_IN);
    }
    if req_acc != host_acc {
        return Err(LOGIN_MSG_ACCOUNT_MISMATCH);
    }
    if ct_eq(req_hash.as_bytes(), host_hash.as_bytes()) {
        Ok(())
    } else {
        Err(LOGIN_MSG_ACCOUNT_VERIFY_FAILED)
    }
}

pub async fn verify_same_account(
    _peer_id: &str,
    client_account: &str,
    client_token: &str,
) -> Result<(), &'static str> {
    let Some(host_account) = host_account_name() else {
        return Err(LOGIN_MSG_HOST_NOT_SIGNED_IN);
    };
    let Some(host_token) = host_account_token(&host_account) else {
        return Err(LOGIN_MSG_HOST_NOT_SIGNED_IN);
    };
    verify_same_account_local(&host_account, &host_token, client_account, client_token)
}

/// Keep the on-screen ID out of the stock rendezvous directory, even on a shared server.
pub fn rendezvous_device_id(id: &str) -> String {
    use hbb_common::sha2::{Digest, Sha256};

    if !LAN_OR_RELAY || id.is_empty() {
        return id.to_owned();
    }
    let mut hash = Sha256::new();
    hash.update(b"remoteplay-rendezvous-v1:");
    hash.update(id.as_bytes());
    format!("rp{}", hex::encode(&hash.finalize()[..7]))
}

pub fn private_rendezvous_server() -> Option<String> {
    if LAN_OR_RELAY {
        return Some(BUILTIN_RENDEZVOUS_SERVER.to_owned());
    }
    use base::config::keys::OPTION_CUSTOM_RENDEZVOUS_SERVER;
    use hbb_common::config::{Config, RENDEZVOUS_PORT};

    let server = Config::get_option(OPTION_CUSTOM_RENDEZVOUS_SERVER);
    private_server_address(&server)
        .map(|server| socket_client::check_port(server, RENDEZVOUS_PORT))
}

fn private_server_address(value: &str) -> Option<&str> {
    let address = value.trim();
    if address.is_empty()
        || address.eq_ignore_ascii_case("public")
        || crate::is_public(address)
    {
        return None;
    }
    Some(address)
}

#[cfg(windows)]
pub fn migrate_local_server_profile() {
    use base::config::keys::OPTION_CUSTOM_RENDEZVOUS_SERVER;
    use hbb_common::{
        config::{Config, LocalConfig},
        toml::Value,
    };

    const IMPORTED: &str = "remoteplay-server-profile-imported";
    if LocalConfig::get_option(IMPORTED) == "Y" {
        return;
    }
    LocalConfig::set_option(IMPORTED.to_owned(), "Y".to_owned());
    let mut current = Config::get_options();
    if current.contains_key(OPTION_CUSTOM_RENDEZVOUS_SERVER) {
        return;
    }
    let Some(app_data) = std::env::var_os("APPDATA") else {
        return;
    };
    let previous = std::path::PathBuf::from(app_data)
        .join("RustDesk")
        .join("config")
        .join("RustDesk2.toml");
    let Ok(config) = std::fs::read_to_string(previous) else {
        return;
    };
    let Ok(config) = config.parse::<Value>() else {
        hbb_common::log::warn!("Could not read the previous server settings");
        return;
    };
    let Some(options) = config.get("options").and_then(Value::as_table) else {
        return;
    };
    let Some(server) = options
        .get(OPTION_CUSTOM_RENDEZVOUS_SERVER)
        .and_then(Value::as_str)
        .and_then(private_server_address)
    else {
        return;
    };
    current.insert(OPTION_CUSTOM_RENDEZVOUS_SERVER.to_owned(), server.to_owned());
    if let Some(relay) = options.get("relay-server").and_then(Value::as_str).and_then(private_server_address) {
        current.insert("relay-server".to_owned(), relay.to_owned());
    }
    if let Some(key) = options.get("key").and_then(Value::as_str) {
        current.insert("key".to_owned(), key.to_owned());
    }
    Config::set_options(current);
    hbb_common::log::info!("Imported the previous private server configuration");
}

pub fn allow_lan_tcp(server_reports_lan: bool, source: IpAddr, peer: IpAddr) -> bool {
    server_reports_lan && same_lan(source, peer)
}

pub const LAN_UDP_ATTEMPT: std::time::Duration = std::time::Duration::from_millis(900);

pub async fn bind_physical_udp(local: SocketAddr) -> ResultType<hbb_common::tokio::net::UdpSocket> {
    #[cfg(windows)]
    return windows::bind_udp(local).await;
    #[cfg(not(windows))]
    {
        #[cfg(target_os = "android")]
        hbb_common::anyhow::ensure!(android_physical_ready(), "No physical network available");
        Ok(hbb_common::tokio::net::UdpSocket::bind(local).await?)
    }
}

fn usable_lan_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => ip.is_private() || ip.is_link_local(),
        IpAddr::V6(ip) => ip.is_unique_local() || ip.is_unicast_link_local(),
    }
}

#[cfg(any(target_os = "windows", target_os = "android", test))]
fn same_ipv4_subnet(source: std::net::Ipv4Addr, peer: std::net::Ipv4Addr, mask: u32) -> bool {
    mask != 0 && (u32::from(source) & mask) == (u32::from(peer) & mask)
}

pub fn same_lan(source: IpAddr, target: IpAddr) -> bool {
    if !usable_lan_address(target) || source == target {
        return false;
    }
    #[cfg(target_os = "windows")]
    return windows::adapters()
        .iter()
        .any(|adapter| IpAddr::V4(adapter.address) == source && adapter.contains(target));
    #[cfg(target_os = "android")]
    return default_net::get_interfaces().into_iter().any(|nic| {
        if !(nic.name.starts_with("wlan") || nic.name.starts_with("eth")) {
            return false;
        }
        match (source, target) {
            (IpAddr::V4(source), IpAddr::V4(target)) => nic.ipv4.iter().any(|network| {
                let mask = u32::from(network.netmask);
                network.addr == source && same_ipv4_subnet(source, target, mask)
            }),
            (IpAddr::V6(source), IpAddr::V6(target)) => nic.ipv6.iter().any(|network| {
                let mask = u128::from(network.netmask);
                network.addr == source
                    && mask != 0
                    && u128::from(source) & mask == u128::from(target) & mask
            }),
            _ => false,
        }
    });
    #[cfg(not(any(target_os = "windows", target_os = "android")))]
    false
}

pub async fn connect_tcp<'t, T>(target: T, ms: u64) -> ResultType<Stream>
where
    T: IntoTargetAddr<'t> + ToSocketAddrs + IsResolvedSocketAddr + std::fmt::Display,
{
    if LAN_OR_RELAY {
        return connect_tcp_local(target, None, ms).await;
    }
    socket_client::connect_tcp(target, ms).await
}

pub async fn connect_tcp_local<'t, T>(
    target: T,
    local: Option<SocketAddr>,
    ms: u64,
) -> ResultType<Stream>
where
    T: IntoTargetAddr<'t> + ToSocketAddrs + IsResolvedSocketAddr + std::fmt::Display,
{
    #[cfg(target_os = "windows")]
    return windows::connect(&target.to_string(), local, ms).await;
    #[cfg(target_os = "android")]
    {
        hbb_common::anyhow::ensure!(android_physical_ready(), "No physical network available");
        let addresses = android_addresses(target, ms).await?;
        let mut error = hbb_common::anyhow::anyhow!("No usable address for the physical network");
        for address in addresses {
            if local.is_some_and(|local| local.is_ipv4() != address.is_ipv4()) {
                continue;
            }
            match hbb_common::tcp::FramedStream::new(address, local, ms).await {
                Ok(stream) => return Ok(Stream::Tcp(stream)),
                Err(err) => error = err,
            }
        }
        return Err(error);
    }
    #[cfg(not(any(target_os = "windows", target_os = "android")))]
    socket_client::connect_tcp_local(target, local, ms).await
}

pub async fn new_udp_for(host: &str, ms: u64) -> ResultType<(FramedSocket, TargetAddr<'static>)> {
    new_udp_for_attempt(host, ms, 0).await
}

pub async fn new_udp_for_attempt(
    host: &str,
    ms: u64,
    _attempt: usize,
) -> ResultType<(FramedSocket, TargetAddr<'static>)> {
    #[cfg(target_os = "windows")]
    return windows::registration_socket(host, ms, _attempt).await;
    #[cfg(target_os = "android")]
    {
        hbb_common::anyhow::ensure!(android_physical_ready(), "No physical network available");
        let target = android_addresses(host, ms)
            .await?
            .into_iter()
            .next()
            .ok_or_else(|| hbb_common::anyhow::anyhow!("Could not resolve rendezvous server"))?;
        let local = hbb_common::config::Config::get_any_listen_addr(target.is_ipv4());
        return Ok((FramedSocket::new(local).await?, TargetAddr::Ip(target)));
    }
    #[cfg(not(any(target_os = "windows", target_os = "android")))]
    socket_client::new_udp_for(host, ms).await
}

#[cfg(target_os = "android")]
static ANDROID_PHYSICAL_READY: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

#[cfg(target_os = "android")]
fn android_physical_ready() -> bool {
    ANDROID_PHYSICAL_READY.load(std::sync::atomic::Ordering::Acquire)
}

#[cfg(target_os = "android")]
async fn android_addresses(target: impl ToSocketAddrs, ms: u64) -> ResultType<Vec<SocketAddr>> {
    let mut addresses: Vec<_> =
        hbb_common::timeout(ms, hbb_common::tokio::net::lookup_host(target))
            .await??
            .collect();
    addresses.sort_by_key(SocketAddr::is_ipv6);
    Ok(addresses)
}

#[cfg(target_os = "android")]
static ANDROID_PHYSICAL_ROUTE: std::sync::atomic::AtomicU64 =
    std::sync::atomic::AtomicU64::new(0);

#[cfg(target_os = "android")]
pub(crate) fn android_local_route() -> Option<u64> {
    let (generation, local) = android_physical_route();
    local.then_some(generation)
}

#[cfg(target_os = "android")]
pub(crate) fn android_physical_route() -> (u64, bool) {
    let route = ANDROID_PHYSICAL_ROUTE.load(std::sync::atomic::Ordering::Acquire);
    (route >> 1, route & 1 != 0)
}

#[cfg(target_os = "android")]
#[no_mangle]
pub extern "system" fn Java_ffi_FFI_setPhysicalNetworkReady(
    _: jni::JNIEnv<'_>,
    _: jni::objects::JClass<'_>,
    ready: jni::sys::jboolean,
    local: jni::sys::jboolean,
) {
    ANDROID_PHYSICAL_READY.store(ready != 0, std::sync::atomic::Ordering::Release);
    ANDROID_PHYSICAL_ROUTE.fetch_update(
        std::sync::atomic::Ordering::AcqRel,
        std::sync::atomic::Ordering::Acquire,
        |route| Some(((route & !1).wrapping_add(2)) | u64::from(ready != 0 && local != 0)),
    ).ok();
    crate::rendezvous_mediator::RendezvousMediator::restart();
}

#[cfg(target_os = "windows")]
mod windows {
    use super::*;
    use ::windows::{
        core::PCWSTR,
        Win32::{
            Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR},
            NetworkManagement::{
                Dns::{
                    DnsFree, DnsFreeRecordList, DnsQueryEx, DNS_QUERY_BYPASS_CACHE,
                    DNS_QUERY_REQUEST, DNS_QUERY_REQUEST_VERSION1, DNS_QUERY_RESULT,
                    DNS_QUERY_RESULTS_VERSION1, DNS_RECORDW, DNS_TYPE_A,
                },
                IpHelper::{
                    GetAdaptersAddresses, GetIfEntry2, IP_ADAPTER_ADDRESSES_LH, MIB_IF_ROW2,
                    GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER,
                    GAA_FLAG_SKIP_FRIENDLY_NAME, GAA_FLAG_SKIP_MULTICAST,
                },
                Ndis::IfOperStatusUp,
            },
            Networking::WinSock::{
                setsockopt, WSAGetLastError, AF_INET, IPPROTO_IP, IP_UNICAST_IF, SOCKADDR_IN,
                SOCKET, SOCKET_ERROR,
            },
        },
    };
    use hbb_common::{
        anyhow::{anyhow, Context},
        tokio::{
            self,
            net::{TcpSocket, UdpSocket},
        },
        tokio_util::{codec::BytesCodec, udp::UdpFramed},
    };
    use std::{net::Ipv4Addr, os::windows::io::AsRawSocket};

    #[derive(Clone, Copy)]
    pub(super) struct Adapter {
        pub address: Ipv4Addr,
        prefix: u8,
        index: u32,
    }

    impl Adapter {
        pub fn contains(self, target: IpAddr) -> bool {
            let IpAddr::V4(target) = target else {
                return false;
            };
            let mask = u32::MAX << (32 - self.prefix);
            same_ipv4_subnet(self.address, target, mask)
        }

        fn pin(self, socket: &impl AsRawSocket) -> std::io::Result<()> {
            let index = self.index.to_be_bytes();
            let result = unsafe {
                setsockopt(
                    SOCKET(socket.as_raw_socket() as usize),
                    IPPROTO_IP.0,
                    IP_UNICAST_IF,
                    Some(&index),
                )
            };
            if result == SOCKET_ERROR {
                return Err(std::io::Error::from_raw_os_error(
                    unsafe { WSAGetLastError() }.0,
                ));
            }
            Ok(())
        }
    }

    pub(super) fn adapters() -> Vec<Adapter> {
        // The general interface enumerator calls SendARP to resolve each gateway's MAC.
        // A gateway that does not answer ARP can consume the entire UDP setup deadline.
        let flags = GAA_FLAG_INCLUDE_GATEWAYS
            | GAA_FLAG_SKIP_ANYCAST
            | GAA_FLAG_SKIP_MULTICAST
            | GAA_FLAG_SKIP_DNS_SERVER
            | GAA_FLAG_SKIP_FRIENDLY_NAME;
        let mut bytes = 15_000u32;
        for _ in 0..3 {
            // A typed buffer supplies the alignment Windows requires for the returned list.
            let item_size = std::mem::size_of::<IP_ADAPTER_ADDRESSES_LH>();
            let count = (bytes as usize + item_size - 1) / item_size;
            let mut buffer = vec![IP_ADAPTER_ADDRESSES_LH::default(); count];
            let result = unsafe {
                GetAdaptersAddresses(
                    AF_INET.0 as u32,
                    flags,
                    None,
                    Some(buffer.as_mut_ptr()),
                    &mut bytes,
                )
            };
            if result == ERROR_BUFFER_OVERFLOW.0 {
                continue;
            }
            if result != NO_ERROR.0 {
                return Vec::new();
            }

            let mut found = Vec::new();
            let mut next = buffer.as_ptr();
            // The API's adapter and unicast links refer to records in this live buffer.
            while let Some(nic) = unsafe { next.as_ref() } {
                next = nic.Next;
                let index = unsafe { nic.Anonymous1.Anonymous.IfIndex };
                let mut row = MIB_IF_ROW2 {
                    InterfaceIndex: index,
                    ..Default::default()
                };
                if index == 0
                    || unsafe { GetIfEntry2(&mut row) }.0 != NO_ERROR.0
                    || row.OperStatus != IfOperStatusUp
                    || row.InterfaceAndOperStatusFlags._bitfield & 1 == 0
                {
                    continue;
                }
                let mut unicast = nic.FirstUnicastAddress;
                while let Some(entry) = unsafe { unicast.as_ref() } {
                    unicast = entry.Next;
                    let sockaddr = entry.Address.lpSockaddr;
                    let prefix = entry.OnLinkPrefixLength;
                    if sockaddr.is_null()
                        || entry.Address.iSockaddrLength < std::mem::size_of::<SOCKADDR_IN>() as i32
                        || unsafe { (*sockaddr).sa_family } != AF_INET
                        || !(1..=32).contains(&prefix)
                    {
                        continue;
                    }
                    let address = Ipv4Addr::from(
                        unsafe { (*sockaddr.cast::<SOCKADDR_IN>()).sin_addr.S_un.S_addr }
                            .to_ne_bytes(),
                    );
                    let octets = address.octets();
                    if !address.is_loopback()
                        && !address.is_unspecified()
                        && !address.is_link_local()
                        && !(octets[0] == 198 && matches!(octets[1], 18 | 19))
                    {
                        found.push((
                            nic.FirstGatewayAddress.is_null(),
                            Adapter { address, prefix, index },
                        ));
                    }
                }
            }
            found.sort_by_key(|(no_gateway, adapter)| (*no_gateway, adapter.index));
            return found.into_iter().map(|(_, adapter)| adapter).collect();
        }
        Vec::new()
    }

    pub(super) async fn bind_udp(local: SocketAddr) -> ResultType<UdpSocket> {
        let adapter = adapters()
            .into_iter()
            .find(|adapter| IpAddr::V4(adapter.address) == local.ip())
            .context("No physical interface for the UDP address")?;
        let socket = UdpSocket::bind(local).await?;
        adapter.pin(&socket)?;
        Ok(socket)
    }

    async fn resolve(target: &str, interface: u32, ms: u64) -> ResultType<Vec<SocketAddr>> {
        if let Ok(address) = target.parse::<SocketAddr>() {
            return Ok(vec![address]);
        }
        let (host, port) = target.rsplit_once(':').context("Destination has no port")?;
        let port: u16 = port.parse()?;
        let host: Vec<u16> = host.encode_utf16().chain([0]).collect();
        hbb_common::timeout(
            ms,
            tokio::task::spawn_blocking(move || {
                let request = DNS_QUERY_REQUEST {
                    Version: DNS_QUERY_REQUEST_VERSION1.0,
                    QueryName: PCWSTR(host.as_ptr()),
                    QueryType: DNS_TYPE_A.0,
                    QueryOptions: DNS_QUERY_BYPASS_CACHE.0.into(),
                    InterfaceIndex: interface,
                    ..Default::default()
                };
                let mut response = DNS_QUERY_RESULT {
                    Version: DNS_QUERY_RESULTS_VERSION1.0,
                    ..Default::default()
                };
                let status = unsafe { DnsQueryEx(&request, &mut response, None) };
                let mut addresses = Vec::new();
                if status == 0 && response.QueryStatus == 0 {
                    let mut cursor = response.pQueryRecords.cast::<DNS_RECORDW>();
                    while let Some(record) = unsafe { cursor.as_ref() } {
                        if record.wType == DNS_TYPE_A.0 {
                            let address =
                                Ipv4Addr::from(unsafe { record.Data.A.IpAddress }.to_ne_bytes());
                            addresses.push(SocketAddr::new(address.into(), port));
                        }
                        cursor = record.pNext;
                    }
                }
                if !response.pQueryRecords.is_null() {
                    unsafe { DnsFree(Some(response.pQueryRecords.cast()), DnsFreeRecordList) };
                }
                if addresses.is_empty() {
                    return Err(anyhow!(
                        "Physical DNS lookup failed ({status}/{})",
                        response.QueryStatus
                    ));
                }
                Ok(addresses)
            }),
        )
        .await??
    }

    pub async fn connect(target: &str, local: Option<SocketAddr>, ms: u64) -> ResultType<Stream> {
        let adapters = tokio::task::spawn_blocking(adapters).await?;
        let attempts = adapters
            .into_iter()
            .filter(|adapter| local.map_or(true, |addr| IpAddr::V4(adapter.address) == addr.ip()))
            .map(|adapter| Box::pin(connect_via(adapter, target, local, ms)))
            .collect::<Vec<_>>();
        hbb_common::anyhow::ensure!(!attempts.is_empty(), "No physical IPv4 network available");
        let (stream, _) =
            hbb_common::timeout(ms, hbb_common::futures::future::select_ok(attempts))
                .await?
                .with_context(|| format!("Failed to connect to {target} via a physical network"))?;
        Ok(stream)
    }

    pub async fn connect_raw_tcp(target: &str, ms: u64) -> ResultType<tokio::net::TcpStream> {
        let adapters = tokio::task::spawn_blocking(adapters).await?;
        let attempts = adapters
            .into_iter()
            .map(|adapter| Box::pin(connect_raw_via(adapter, target, ms)))
            .collect::<Vec<_>>();
        hbb_common::anyhow::ensure!(!attempts.is_empty(), "No physical IPv4 network available");
        let (stream, _) =
            hbb_common::timeout(ms, hbb_common::futures::future::select_ok(attempts))
                .await?
                .with_context(|| format!("Failed to connect to {target} via a physical network"))?;
        Ok(stream)
    }

    async fn connect_raw_via(
        adapter: Adapter,
        target: &str,
        ms: u64,
    ) -> ResultType<tokio::net::TcpStream> {
        let endpoints = resolve(target, adapter.index, ms).await?;
        let mut error = anyhow!("No IPv4 address for {target}");
        for endpoint in endpoints.into_iter().filter(SocketAddr::is_ipv4) {
            let attempt = async {
                let socket = TcpSocket::new_v4()?;
                adapter.pin(&socket)?;
                socket.set_reuseaddr(true)?;
                socket.bind(SocketAddr::new(adapter.address.into(), 0))?;
                let stream = hbb_common::timeout(ms, socket.connect(endpoint)).await??;
                stream.set_nodelay(true)?;
                Ok::<_, hbb_common::anyhow::Error>(stream)
            }
            .await;
            match attempt {
                Ok(stream) => return Ok(stream),
                Err(err) => error = err,
            }
        }
        Err(error.context(format!(
            "Failed to connect to {target} via the physical network"
        )))
    }

    async fn connect_via(
        adapter: Adapter,
        target: &str,
        local: Option<SocketAddr>,
        ms: u64,
    ) -> ResultType<Stream> {
        let endpoints = resolve(target, adapter.index, ms).await?;
        let mut error = anyhow!("No IPv4 address for {target}");
        for endpoint in endpoints.into_iter().filter(SocketAddr::is_ipv4) {
            let attempt = async {
                let socket = TcpSocket::new_v4()?;
                adapter.pin(&socket)?;
                socket.set_reuseaddr(true)?;
                socket.bind(SocketAddr::new(
                    adapter.address.into(),
                    local.map_or(0, |addr| addr.port()),
                ))?;
                let stream = hbb_common::timeout(ms, socket.connect(endpoint)).await??;
                stream.set_nodelay(true)?;
                let bound = stream.local_addr()?;
                Ok::<_, hbb_common::anyhow::Error>(Stream::from(stream, bound))
            }
            .await;
            match attempt {
                Ok(stream) => return Ok(stream),
                Err(err) => error = err,
            }
        }
        Err(error.context(format!(
            "Failed to connect to {target} via the physical network"
        )))
    }

    pub async fn registration_socket(
        host: &str,
        ms: u64,
        attempt: usize,
    ) -> ResultType<(FramedSocket, TargetAddr<'static>)> {
        let adapters = tokio::task::spawn_blocking(adapters).await?;
        hbb_common::anyhow::ensure!(!adapters.is_empty(), "No physical IPv4 network available");
        let offset = attempt % adapters.len();
        let mut error = anyhow!("No IPv4 address for rendezvous server");
        for adapter in adapters[offset..].iter().chain(&adapters[..offset]) {
            let socket = async {
                let endpoint = resolve(host, adapter.index, ms).await?
                    .into_iter().find(SocketAddr::is_ipv4)
                    .context("No IPv4 address for rendezvous server")?;
                let socket = UdpSocket::bind((adapter.address, 0)).await?;
                adapter.pin(&socket)?;
                Ok::<_, hbb_common::anyhow::Error>((socket, endpoint))
            }.await;
            match socket {
                Ok((socket, endpoint)) => return Ok((
                    FramedSocket::Direct(UdpFramed::new(socket, BytesCodec::new())),
                    TargetAddr::Ip(endpoint),
                )),
                Err(err) => error = err,
            }
        }
        Err(error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Ipv4Addr;

    #[test]
    fn device_id_requires_ascii_digits_and_expires_at_the_configured_second() {
        assert!(valid_device_id("01234567"));
        assert!(!valid_device_id("1234567"));
        assert!(!valid_device_id("1234567a"));
        assert!(!valid_device_id("１２３４５６７８"));
        assert!(device_id_active_at("01234567:200", "01234567", 199));
        assert!(!device_id_active_at("01234567:200", "01234567", 200));
        assert!(!device_id_active_at("01234567:0", "12345678", 200));
        assert!(device_id_active_at("01234567:0", "01234567", 200));
    }

    #[cfg(any(target_os = "windows", target_os = "android"))]
    #[test]
    fn remoteplay_uses_a_distinct_rendezvous_id_for_the_same_display_id() {
        let alias = rendezvous_device_id("123456789");
        assert_eq!(alias, "rpc9b4ec2c13aeca");
        assert!(hbb_common::is_valid_custom_id(&alias));
        assert_ne!(rendezvous_device_id("123456780"), alias);
    }

    #[test]
    fn lan_direct_requires_a_server_local_candidate_and_a_local_address() {
        let source = IpAddr::V4(Ipv4Addr::new(10, 50, 1, 2));
        let same_prefix = IpAddr::V4(Ipv4Addr::new(10, 50, 1, 3));
        let public = IpAddr::V4(Ipv4Addr::new(8, 8, 8, 8));
        assert!(!allow_lan_tcp(false, source, same_prefix));
        assert!(!allow_lan_tcp(true, source, public));
        assert!(!allow_lan_tcp(true, source, source));
    }

    #[test]
    fn physical_lan_subnet_respects_prefix_boundaries() {
        let source = Ipv4Addr::new(10, 50, 1, 10);
        assert!(same_ipv4_subnet(
            source,
            Ipv4Addr::new(10, 50, 1, 11),
            0xffff_ff00
        ));
        assert!(!same_ipv4_subnet(
            source,
            Ipv4Addr::new(10, 50, 2, 11),
            0xffff_ff00
        ));
        assert!(!same_ipv4_subnet(source, Ipv4Addr::new(10, 50, 2, 11), 0));
    }

    #[test]
    fn account_normalization_and_json_extraction() {
        assert_eq!(normalize_account("  Alice "), Some("alice".into()));
        assert_eq!(normalize_account("   "), None);
        assert_eq!(
            extract_user_info_account(r#"{"name":"Bob","display_name":"Bobby"}"#),
            Some("bob".into())
        );
        assert_eq!(extract_user_info_account("not-json"), None);
    }

    #[test]
    fn device_kind_and_mobile_to_desktop_detection() {
        assert_eq!(classify_platform("Android"), DeviceKind::Mobile);
        assert_eq!(classify_platform("iOS"), DeviceKind::Mobile);
        assert_eq!(classify_platform("Windows"), DeviceKind::Desktop);
        assert_eq!(classify_platform("Mac OS"), DeviceKind::Desktop);
        assert_eq!(classify_platform("Linux"), DeviceKind::Desktop);
        assert_eq!(classify_platform(""), DeviceKind::Unknown);

        assert!(is_mobile_controlling_desktop("Android", "Windows"));
        assert!(is_mobile_controlling_desktop("iOS", "Mac OS"));
        assert!(!is_mobile_controlling_desktop("Android", "Android"));
        assert!(!is_mobile_controlling_desktop("Windows", "Windows"));
        assert!(!is_mobile_controlling_desktop("Windows", "Android"));
    }

    #[test]
    fn custom_password_respects_expiry() {
        let hash = hash_custom_password("MySecret123");
        assert!(hash.starts_with("sha256:"));
        assert_eq!(verify_custom_password_at("MySecret123", &hash, "0", 1000), Ok(()));
        assert_eq!(verify_custom_password_at("MySecret123", &hash, "2000", 1000), Ok(()));
        assert_eq!(
            verify_custom_password_at("MySecret123", &hash, "999", 1000),
            Err(LOGIN_MSG_CUSTOM_PASSWORD_EXPIRED)
        );
        assert_eq!(
            verify_custom_password_at("Wrong", &hash, "0", 1000),
            Err(LOGIN_MSG_CUSTOM_PASSWORD_WRONG)
        );
        assert_eq!(
            verify_custom_password_at("MySecret123", "", "0", 1000),
            Err(LOGIN_MSG_CUSTOM_PASSWORD_NOT_SET)
        );

        assert!(is_locked_server_option("custom-rendezvous-server"));
        assert!(is_locked_server_option("api-server"));
        assert!(!is_locked_server_option(OPTION_DEVICE_ID_LEASE));

        let cred = hash_account_credential("Alice", "pass123");
        assert!(cred.starts_with("sha256:"));
        assert_eq!(verify_same_account_local("alice", &cred, "Alice", "pass123"), Ok(()));
        assert_eq!(verify_same_account_local("alice", &cred, "alice", &cred), Ok(()));
        assert_eq!(
            verify_same_account_local("alice", &cred, "alice", "wrong"),
            Err(LOGIN_MSG_ACCOUNT_VERIFY_FAILED)
        );
        assert_eq!(
            verify_same_account_local("alice", &cred, "bob", "pass123"),
            Err(LOGIN_MSG_ACCOUNT_MISMATCH)
        );

        let pong = format_discovery_pong_cmd("remoteplay-device-v1", Some("deadbeef01020304"));
        assert_eq!(
            parse_discovery_pong_cmd(&pong, "remoteplay-device-v1", Some("deadbeef01020304")),
            (true, true)
        );
        assert_eq!(
            parse_discovery_pong_cmd(&pong, "remoteplay-device-v1", Some("0000000000000000")),
            (true, false)
        );
        assert_eq!(
            parse_discovery_pong_cmd("remoteplay-device-v1", "remoteplay-device-v1", Some("deadbeef01020304")),
            (true, false)
        );
    }

    #[test]
    fn custom_password_authorizes_direct_without_host_consent() {
        let hash = hash_custom_password("Pass8888");
        assert_eq!(
            evaluate_custom_password_or_consent(true, "Pass8888", &hash, "0", 1000),
            Some(RemotePlayAuthResult::AuthorizedDirect)
        );
        assert_eq!(
            evaluate_custom_password_or_consent(false, "Pass8888", &hash, "0", 1000),
            Some(RemotePlayAuthResult::AuthorizedDirect)
        );
        assert_eq!(
            evaluate_custom_password_or_consent(true, "Wrong", &hash, "0", 1000),
            Some(RemotePlayAuthResult::Rejected(LOGIN_MSG_CUSTOM_PASSWORD_WRONG))
        );
        assert_eq!(
            evaluate_custom_password_or_consent(true, "", &hash, "0", 1000),
            Some(RemotePlayAuthResult::RequireHostConsent)
        );
        assert_eq!(
            evaluate_custom_password_or_consent(false, "", &hash, "0", 1000),
            None
        );
    }

    #[test]
    fn derives_directory_server_addr_from_rendezvous_host() {
        assert_eq!(
            directory_server_addr("192.0.2.10:21116").as_deref(),
            Some("192.0.2.10:21114")
        );
        assert_eq!(
            directory_server_addr("example.com").as_deref(),
            Some("example.com:21114")
        );
        assert_eq!(directory_server_addr(""), None);
    }

    #[test]
    fn parses_directory_power_poll_responses() {
        let restart_resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"ok\":true,\"command\":{\"id\":\"c1\",\"action\":\"restart\"}}";
        assert_eq!(
            parse_power_poll_action(restart_resp),
            Some(RemotePowerAction::Restart)
        );

        let chunked_shutdown = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n36\r\n{\"ok\":true,\"command\":{\"id\":\"c2\",\"action\":\"shutdown\"}}\r\n0\r\n\r\n";
        assert_eq!(
            parse_power_poll_action(chunked_shutdown),
            Some(RemotePowerAction::Shutdown)
        );

        let empty_resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"ok\":true,\"command\":null}";
        assert_eq!(parse_power_poll_action(empty_resp), None);

        let unauth_resp = "HTTP/1.1 401 Unauthorized\r\n\r\n{\"ok\":false,\"command\":{\"action\":\"shutdown\"}}";
        assert_eq!(parse_power_poll_action(unauth_resp), None);
    }
}

#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RemotePowerAction {
    Restart,
    Shutdown,
}

#[cfg(any(target_os = "windows", test))]
fn parse_power_poll_action(http_response: &str) -> Option<RemotePowerAction> {
    let (headers, body) = http_response.split_once("\r\n\r\n")?;
    let status_line = headers.lines().next()?;
    if !status_line.contains(" 200 ") {
        return None;
    }
    let start = body.find('{')?;
    let end = body.rfind('}')?;
    if end < start {
        return None;
    }
    let val: serde_json::Value = serde_json::from_str(&body[start..=end]).ok()?;
    if val.get("ok").and_then(|v| v.as_bool()) != Some(true) {
        return None;
    }
    let action = val
        .get("command")
        .and_then(|c| c.get("action"))
        .and_then(|a| a.as_str())?;
    match action {
        "restart" => Some(RemotePowerAction::Restart),
        "shutdown" => Some(RemotePowerAction::Shutdown),
        _ => None,
    }
}

pub fn directory_server_addr(rendezvous: &str) -> Option<String> {
    let trimmed = rendezvous.trim();
    if trimmed.is_empty() {
        return None;
    }
    let host = trimmed
        .rsplit_once(':')
        .map(|(h, _)| h)
        .unwrap_or(trimmed)
        .trim();
    if host.is_empty() {
        return None;
    }
    Some(format!("{host}:{BUILTIN_DIRECTORY_PORT}"))
}

#[cfg(target_os = "windows")]
fn execute_remote_power_action(action: RemotePowerAction) {
    crate::platform::parsec_vdd::release_global();
    crate::platform::parsec_vdd::remove_all_extra_displays();
    let res = match action {
        RemotePowerAction::Restart => {
            system_shutdown::force_reboot().or_else(|_| system_shutdown::reboot())
        }
        RemotePowerAction::Shutdown => {
            system_shutdown::force_shutdown().or_else(|_| system_shutdown::shutdown())
        }
    };
    match res {
        Ok(()) => hbb_common::log::info!("Remote power action {:?} initiated successfully", action),
        Err(err) => {
            hbb_common::log::error!("Failed to execute remote power action {:?}: {err}", action)
        }
    }
}

#[cfg(target_os = "windows")]
async fn post_directory_json(
    target: &str,
    path: &str,
    token: &str,
    body: &str,
) -> ResultType<String> {
    use hbb_common::tokio::io::{AsyncReadExt, AsyncWriteExt};

    let req = format!(
        "POST {path} HTTP/1.1\r\nHost: {target}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let mut stream = windows::connect_raw_tcp(target, 5_000).await?;
    hbb_common::timeout(5_000, stream.write_all(req.as_bytes())).await??;
    let mut resp = Vec::with_capacity(512);
    let mut chunk = [0u8; 512];
    while resp.len() < 4096 {
        match hbb_common::timeout(3_000, stream.read(&mut chunk)).await {
            Ok(Ok(0)) => break,
            Ok(Ok(n)) => resp.extend_from_slice(&chunk[..n]),
            Ok(Err(_)) | Err(_) => break,
        }
    }
    Ok(String::from_utf8_lossy(&resp).into_owned())
}

#[cfg(target_os = "windows")]
pub fn spawn_background_directory_heartbeat() {
    use hbb_common::{config::Config, tokio};
    use std::{
        sync::atomic::{AtomicBool, Ordering},
        time::Duration,
    };

    if !LAN_OR_RELAY {
        return;
    }
    static STARTED: AtomicBool = AtomicBool::new(false);
    if STARTED
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }

    tokio::spawn(async move {
        const LOG_INTERVAL: Duration = Duration::from_secs(60);
        tokio::time::sleep(Duration::from_secs(3)).await;
        let mut ticker = tokio::time::interval(Duration::from_secs(5));
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut tick_count: u64 = 0;
        loop {
            ticker.tick().await;
            let current_tick = tick_count;
            tick_count = tick_count.wrapping_add(1);
            let token = Config::get_option(OPTION_DIRECTORY_TOKEN).trim().to_owned();
            if token.is_empty() {
                continue;
            }
            let device_id = Config::get_id().trim().to_owned();
            if device_id.is_empty()
                || is_expired(&Config::get_option(OPTION_DEVICE_ID_LEASE), now_unix_secs())
            {
                continue;
            }
            let Some(target) = directory_server_addr(BUILTIN_RENDEZVOUS_SERVER) else {
                continue;
            };
            if current_tick % 4 == 0 {
                let hostname = std::env::var("COMPUTERNAME").unwrap_or_default();
                let body = serde_json::json!({
                    "device_id": device_id,
                    "hostname": hostname.trim(),
                    "platform": "Windows",
                })
                .to_string();
                if let Err(err) = post_directory_json(&target, "/api/rp/heartbeat", &token, &body).await {
                    hbb_common::throttled_log!(
                        LOG_INTERVAL,
                        debug,
                        "Background directory heartbeat failed: {err}"
                    );
                }
            }
            let poll_body = serde_json::json!({ "device_id": device_id }).to_string();
            match post_directory_json(&target, "/api/rp/device/power/poll", &token, &poll_body).await {
                Ok(resp) => {
                    if let Some(action) = parse_power_poll_action(&resp) {
                        hbb_common::log::info!(
                            "Received remote power command from directory: {:?}",
                            action
                        );
                        tokio::time::sleep(Duration::from_millis(500)).await;
                        let _ = tokio::task::spawn_blocking(move || {
                            execute_remote_power_action(action);
                        })
                        .await;
                    }
                }
                Err(err) => {
                    hbb_common::throttled_log!(
                        LOG_INTERVAL,
                        debug,
                        "Background directory power poll failed: {err}"
                    );
                }
            }
        }
    });
}

#[cfg(test)]
mod domain_switch_tests {
    use super::*;

    #[test]
    fn builtin_relay_matches_domain_and_legacy_ip() {
        assert!(is_builtin_relay_server("zf.lbwnb450.xyz:21117"));
        assert!(is_builtin_relay_server("8.163.47.66:21117"));
        assert!(!is_builtin_relay_server("1.2.3.4:21117"));
    }

    #[test]
    fn directory_server_addr_supports_domain_rendezvous() {
        assert_eq!(
            directory_server_addr(BUILTIN_RENDEZVOUS_SERVER).as_deref(),
            Some("zf.lbwnb450.xyz:21114")
        );
    }
}
