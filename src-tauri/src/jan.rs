use crate::types::{AppError, InstallResult, InstallStatus};
use crate::util::{self, Logger};
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

const RELEASE_URL: &str = "https://api.github.com/repos/janhq/jan/releases/latest";
const NIGHTLY_URL: &str = "https://app.jan.ai/download/nightly/";
const INSTALL_TIMEOUT: Duration = Duration::from_secs(900);
const SHORT_TIMEOUT: Duration = Duration::from_secs(120);
const PROVIDER: &str = "RCP";
const BASE_URL: &str = "https://inference-rcp.epfl.ch/v1";
const MODELS: [&str; 3] = [
    "epfl-aiaas/small",
    "epfl-aiaas/large",
    "epfl-aiaas/frontier",
];
const DEFAULT_MODEL: &str = "epfl-aiaas/large";
const MIGRATED_KEY: &str = "__settings_migrated_to_backend__";
const PROVIDER_KEY: &str = "model-provider";
const FAVORITES_KEY: &str = "favorite-models";

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Channel {
    Stable,
    Nightly,
}

impl Channel {
    fn name(self) -> &'static str {
        match self {
            Channel::Stable => "Jan",
            Channel::Nightly => "Jan-nightly",
        }
    }

    fn process(self) -> &'static str {
        match self {
            Channel::Stable => "Jan-Desktop",
            Channel::Nightly => "Jan-Desktop-nightly",
        }
    }

    fn id(self) -> String {
        self.name().to_lowercase()
    }
}

#[derive(Debug, Clone, PartialEq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigureJanOutcome {
    pub settings_path: String,
    pub created: bool,
    pub changed: bool,
    pub backup: Option<String>,
    pub selected_model_set: bool,
}

#[derive(Debug, serde::Deserialize)]
struct Release {
    tag_name: String,
    assets: Vec<Asset>,
}

#[derive(Debug, serde::Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
    digest: Option<String>,
}

#[derive(Debug, PartialEq)]
struct Download {
    name: String,
    url: String,
    version: String,
    sha256: Option<String>,
}

#[tauri::command]
pub async fn jan_status(channel: Channel) -> Result<InstallStatus, AppError> {
    util::spawn_blocking(move || status(channel)).await
}

#[tauri::command]
pub async fn jan_running(channel: Channel) -> Result<bool, AppError> {
    let process = channel.process();
    if cfg!(windows) {
        let filter = format!("IMAGENAME eq {process}.exe");
        let output = util::run(
            Path::new("tasklist"),
            &["/FI", &filter, "/NH"],
            SHORT_TIMEOUT,
        )
        .await?;
        return Ok(output
            .stdout
            .to_lowercase()
            .contains(&format!("{process}.exe").to_lowercase()));
    }
    // The full command line, because the kernel truncates process names to 15 characters.
    let pattern = format!("(^|/){process}( |$)");
    Ok(
        util::run(Path::new("pgrep"), &["-f", &pattern], SHORT_TIMEOUT)
            .await?
            .success,
    )
}

#[tauri::command]
pub async fn install_jan(
    app: tauri::AppHandle,
    channel: Channel,
) -> Result<InstallResult, AppError> {
    let log = Logger::new(&app, "jan");
    let name = channel.name();
    let existing = util::spawn_blocking(move || status(channel)).await?;
    if let (true, Some(path)) = (existing.installed, existing.path) {
        let version = existing.version.unwrap_or_else(|| "unknown".to_string());
        log.log(format!("{name} {version} is already installed at {path}"));
        return Ok(InstallResult { version, path });
    }

    let (platform, arch) = (util::platform(), util::arch());
    let (suffix, slug) = target(platform, arch).ok_or_else(|| {
        AppError::new(
            "unsupported",
            if platform == "linux" {
                "Jan has no Linux arm64 build".to_string()
            } else {
                format!("Jan has no build for {platform} {arch}")
            },
        )
    })?;
    let client = util::client()?;
    let download = match channel {
        Channel::Stable => {
            log.log("resolving the latest Jan release");
            stable_download(&util::fetch_text(&client, RELEASE_URL).await?, suffix)?
        }
        Channel::Nightly => {
            log.log("resolving the latest Jan nightly build");
            let url = format!("{NIGHTLY_URL}{slug}");
            let response = client
                .head(&url)
                .send()
                .await
                .and_then(reqwest::Response::error_for_status)
                .map_err(|e| AppError::network(format!("HEAD {url} failed: {e}")))?;
            nightly_download(response.url())?
        }
    };

    let dir = util::temp_dir("jan")?;
    let outcome = install_download(&client, channel, &download, &dir, &log).await;
    util::remove_dir(&dir);
    outcome?;

    let installed = util::spawn_blocking(move || status(channel)).await?;
    match (installed.installed, installed.path) {
        (true, Some(path)) => {
            let version = installed.version.unwrap_or(download.version);
            log.log(format!("{name} {version} is installed at {path}"));
            Ok(InstallResult { version, path })
        }
        _ => Err(AppError::io(format!(
            "the {name} installer finished but no installation was found"
        ))),
    }
}

#[tauri::command]
pub async fn configure_jan(
    channel: Channel,
    token: String,
    fresh_install: bool,
) -> Result<ConfigureJanOutcome, AppError> {
    let token = token.trim().to_string();
    if token.is_empty() {
        return Err(AppError::new("missing-key", "No RCP key is available."));
    }
    if jan_running(channel).await? {
        return Err(AppError::new(
            "jan-running",
            format!("{} is running. Quit it, then retry.", channel.name()),
        ));
    }
    let path = settings_path(channel)?;
    util::spawn_blocking(move || configure_in(&path, &token, fresh_install)).await?
}

#[tauri::command]
pub async fn launch_jan(channel: Channel) -> Result<(), AppError> {
    let path = app_path(channel)?;
    if !path.exists() {
        return Err(AppError::new(
            "unsupported",
            format!("{} is not installed", channel.name()),
        ));
    }
    let spawned = if util::platform() == "macos" {
        Command::new("open").arg(&path).spawn()
    } else {
        Command::new(&path).spawn()
    };
    spawned
        .map(|_| ())
        .map_err(|e| AppError::io(format!("cannot start {}: {e}", channel.name())))
}

fn home() -> Result<PathBuf, AppError> {
    util::home_dir().ok_or_else(|| AppError::io("cannot find the home directory of the user"))
}

fn env_dir(name: &str) -> Option<PathBuf> {
    std::env::var_os(name)
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
}

fn app_path(channel: Channel) -> Result<PathBuf, AppError> {
    let name = channel.name();
    Ok(match util::platform() {
        "macos" => PathBuf::from("/Applications").join(format!("{name}.app")),
        "windows" => env_dir("LOCALAPPDATA")
            .map_or_else(|| home().map(|home| home.join("AppData/Local")), Ok)?
            .join("Programs")
            .join(name)
            .join(format!("{}.exe", channel.process())),
        _ => home()?
            .join("Applications")
            .join(format!("{name}.AppImage")),
    })
}

fn status(channel: Channel) -> InstallStatus {
    match app_path(channel).ok().filter(|path| path.exists()) {
        Some(path) => InstallStatus {
            installed: true,
            version: installed_version(channel, &path),
            path: Some(path.display().to_string()),
        },
        None => InstallStatus {
            installed: false,
            version: None,
            path: None,
        },
    }
}

#[cfg(windows)]
fn installed_version(channel: Channel, _path: &Path) -> Option<String> {
    use winreg::enums::{HKEY_CURRENT_USER, KEY_READ};
    let uninstall = winreg::RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey_with_flags(
            r"Software\Microsoft\Windows\CurrentVersion\Uninstall",
            KEY_READ,
        )
        .ok()?;
    uninstall
        .enum_keys()
        .flatten()
        .filter_map(|name| uninstall.open_subkey_with_flags(&name, KEY_READ).ok())
        .find(|key| {
            key.get_value::<String, _>("DisplayName")
                .is_ok_and(|name| name.eq_ignore_ascii_case(channel.name()))
        })
        .and_then(|key| key.get_value("DisplayVersion").ok())
}

#[cfg(not(windows))]
fn installed_version(_channel: Channel, path: &Path) -> Option<String> {
    if cfg!(target_os = "macos") {
        let plist = std::fs::read_to_string(path.join("Contents/Info.plist")).ok()?;
        return plist_string_value(&plist, "CFBundleShortVersionString");
    }
    let text = std::fs::read_to_string(path.with_extension("version")).ok()?;
    Some(text.trim().to_string()).filter(|text| !text.is_empty())
}

#[cfg(not(windows))]
fn plist_string_value(xml: &str, key: &str) -> Option<String> {
    let marker = format!("<key>{key}</key>");
    let rest = &xml[xml.find(&marker)? + marker.len()..];
    let start = rest.find("<string>")? + "<string>".len();
    let end = rest[start..].find("</string>")? + start;
    Some(rest[start..end].trim().to_string())
}

/// The stable asset suffix and the nightly download slug of one platform.
fn target(platform: &str, arch: &str) -> Option<(&'static str, &'static str)> {
    match (platform, arch) {
        ("windows", "x86_64") => Some(("_x64-setup.exe", "win-x64")),
        ("windows", "aarch64") => Some(("_arm64-setup.exe", "win-arm64")),
        ("macos", _) => Some(("_universal.dmg", "mac-universal")),
        ("linux", "x86_64") => Some(("_amd64.AppImage", "linux-amd64-appimage")),
        _ => None,
    }
}

fn stable_download(json: &str, suffix: &str) -> Result<Download, AppError> {
    let release: Release = serde_json::from_str(json)
        .map_err(|e| AppError::parse(format!("cannot read the Jan release: {e}")))?;
    let asset = release
        .assets
        .into_iter()
        .find(|asset| asset.name.starts_with("Jan_") && asset.name.ends_with(suffix))
        .ok_or_else(|| AppError::parse(format!("the Jan release holds no *{suffix} asset")))?;
    let sha256 = asset
        .digest
        .as_deref()
        .and_then(|digest| digest.strip_prefix("sha256:"))
        .ok_or_else(|| {
            AppError::parse(format!(
                "the Jan release lists no sha256 for {}",
                asset.name
            ))
        })?
        .to_lowercase();
    if !asset
        .browser_download_url
        .starts_with("https://github.com/janhq/jan/releases/download/")
    {
        return Err(AppError::parse(format!(
            "the Jan release asset is not hosted on GitHub: {}",
            asset.browser_download_url
        )));
    }
    Ok(Download {
        version: release.tag_name.trim_start_matches('v').to_string(),
        url: asset.browser_download_url,
        name: asset.name,
        sha256: Some(sha256),
    })
}

fn nightly_download(url: &reqwest::Url) -> Result<Download, AppError> {
    let name = url
        .path_segments()
        .and_then(|mut segments| segments.next_back())
        .unwrap_or_default()
        .to_string();
    if url.scheme() != "https" || name.ends_with("undefined") {
        return Err(AppError::network(format!(
            "no Jan nightly build is available at {url}"
        )));
    }
    let version = name
        .strip_prefix("Jan-nightly_")
        .and_then(|rest| rest.split('_').next())
        .filter(|version| !version.is_empty())
        .ok_or_else(|| AppError::parse(format!("cannot read the Jan nightly version from {name}")))?
        .to_string();
    Ok(Download {
        name,
        url: url.to_string(),
        version,
        sha256: None,
    })
}

fn verify_sha256(path: &Path, expected: &str) -> Result<(), AppError> {
    use sha2::Digest as _;
    use std::io::Read as _;

    let read_error = |e| AppError::io(format!("cannot read {}: {e}", path.display()));
    let mut file = std::fs::File::open(path).map_err(read_error)?;
    let mut hasher = sha2::Sha256::new();
    let mut buffer = vec![0u8; 1 << 20];
    loop {
        let read = file.read(&mut buffer).map_err(read_error)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    let actual: String = hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    if actual != expected {
        return Err(AppError::parse(format!(
            "the download {} does not match the published sha256",
            path.display()
        )));
    }
    Ok(())
}

async fn install_download(
    client: &reqwest::Client,
    channel: Channel,
    download: &Download,
    dir: &Path,
    log: &Logger,
) -> Result<(), AppError> {
    let file = dir.join(&download.name);
    log.log(format!("downloading {}", download.name));
    util::download_to(client, &download.url, &file, log).await?;
    if let Some(expected) = download.sha256.clone() {
        log.log("verifying the download");
        let path = file.clone();
        util::spawn_blocking(move || verify_sha256(&path, &expected)).await??;
    } else {
        log.log("not verified: the nightly build has no published checksum");
    }
    let target = app_path(channel)?;
    match util::platform() {
        "macos" => install_dmg(&file, channel, &target, log).await,
        "windows" => {
            log.log(format!("running the {} installer", channel.name()));
            util::run_checked(&file, &["/S"], INSTALL_TIMEOUT)
                .await
                .map(|_| ())
        }
        _ => install_appimage(&file, channel, &target, &download.version, log).await,
    }
}

async fn install_dmg(
    dmg: &Path,
    channel: Channel,
    target: &Path,
    log: &Logger,
) -> Result<(), AppError> {
    let mount = util::temp_dir("jan-mount")?;
    let mount_path = mount.display().to_string();
    log.log("mounting the Jan disk image");
    util::run_checked(
        Path::new("hdiutil"),
        &[
            "attach",
            &dmg.display().to_string(),
            "-nobrowse",
            "-noverify",
            "-noautoopen",
            "-quiet",
            "-mountpoint",
            &mount_path,
        ],
        SHORT_TIMEOUT,
    )
    .await?;

    let app = format!("{}.app", channel.name());
    log.log(format!("copying {app} to /Applications"));
    let copied = util::run_checked(
        Path::new("ditto"),
        &[
            &mount.join(&app).display().to_string(),
            &target.display().to_string(),
        ],
        INSTALL_TIMEOUT,
    )
    .await
    .map(|_| ());

    let _ = util::run(
        Path::new("hdiutil"),
        &["detach", &mount_path, "-quiet"],
        SHORT_TIMEOUT,
    )
    .await;
    util::remove_dir(&mount);
    copied
}

async fn install_appimage(
    appimage: &Path,
    channel: Channel,
    target: &Path,
    version: &str,
    log: &Logger,
) -> Result<(), AppError> {
    let home = home()?;
    let io_error = |path: &Path, e: std::io::Error| {
        AppError::io(format!("cannot write {}: {e}", path.display()))
    };
    log.log(format!(
        "installing the Jan AppImage to {}",
        target.display()
    ));
    let parent = target.parent().unwrap_or(&home);
    std::fs::create_dir_all(parent).map_err(|e| io_error(parent, e))?;
    // Copy, not rename: the download lives in the temp directory, usually another filesystem.
    let _ = std::fs::remove_file(target);
    std::fs::copy(appimage, target).map_err(|e| io_error(target, e))?;
    set_mode(target, 0o755)?;
    let version_file = target.with_extension("version");
    std::fs::write(&version_file, format!("{version}\n"))
        .map_err(|e| io_error(&version_file, e))?;

    let icons = home.join(".local/share/icons");
    let icon = icons.join(format!("{}.png", channel.id()));
    let source = target.to_path_buf();
    let extracted = util::spawn_blocking(move || {
        std::fs::create_dir_all(&icons).ok()?;
        extract_icon(&source, &icon)
    })
    .await
    .ok()
    .flatten();
    let icon = extracted.map_or_else(
        || "application-x-executable".to_string(),
        |path| path.display().to_string(),
    );

    let applications = home.join(".local/share/applications");
    std::fs::create_dir_all(&applications).map_err(|e| io_error(&applications, e))?;
    let entry = applications.join(format!("{}.desktop", channel.id()));
    std::fs::write(&entry, desktop_entry(channel.name(), target, &icon))
        .map_err(|e| io_error(&entry, e))?;
    log.log(format!("added the Jan menu entry at {}", entry.display()));
    Ok(())
}

fn desktop_entry(name: &str, exec: &Path, icon: &str) -> String {
    format!(
        "[Desktop Entry]\n\
         Type=Application\n\
         Name={name}\n\
         Exec=\"{}\"\n\
         Icon={icon}\n\
         Terminal=false\n\
         Categories=Utility;\n",
        exec.display()
    )
}

/// The largest png inside the AppImage, copied to `dest`.
fn extract_icon(appimage: &Path, dest: &Path) -> Option<PathBuf> {
    let scratch = util::temp_dir("jan-icon").ok()?;
    let _ = util::run_with_timeout(
        appimage,
        &["--appimage-extract", "*.png"],
        SHORT_TIMEOUT,
        Some(scratch.clone()),
    );
    let mut found = Vec::new();
    png_files(&scratch.join("squashfs-root"), &mut found);
    let icon = found
        .into_iter()
        .max_by_key(|path| std::fs::metadata(path).map(|item| item.len()).unwrap_or(0))
        .and_then(|source| std::fs::copy(source, dest).ok())
        .map(|_| dest.to_path_buf());
    util::remove_dir(&scratch);
    icon
}

fn png_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            png_files(&path, out);
        } else if path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("png"))
        {
            out.push(path);
        }
    }
}

fn set_mode(path: &Path, mode: u32) -> Result<(), AppError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
            .map_err(|e| AppError::io(format!("cannot set the mode of {}: {e}", path.display())))?;
    }
    #[cfg(not(unix))]
    let _ = (path, mode);
    Ok(())
}

/// `$JAN_DATA_ROOT` when absolute, else the platform data directory.
fn data_base() -> Result<PathBuf, AppError> {
    if let Some(root) = env_dir("JAN_DATA_ROOT") {
        return Ok(root);
    }
    Ok(match util::platform() {
        "windows" => env_dir("APPDATA")
            .map_or_else(|| home().map(|home| home.join("AppData/Roaming")), Ok)?,
        "macos" => home()?.join("Library/Application Support"),
        _ => env_dir("XDG_DATA_HOME")
            .map_or_else(|| home().map(|home| home.join(".local/share")), Ok)?,
    })
}

/// `override_folder` (`$JAN_DATA_FOLDER`), else `data_folder` of `<root>/settings.json`, else `<root>/data`.
fn data_folder(root: &Path, override_folder: Option<PathBuf>) -> PathBuf {
    override_folder
        .filter(|folder| !folder.as_os_str().is_empty())
        .or_else(|| {
            let text = std::fs::read_to_string(root.join("settings.json")).ok()?;
            let config: Value = serde_json::from_str(&text).ok()?;
            config["data_folder"]
                .as_str()
                .filter(|folder| !folder.is_empty())
                .map(PathBuf::from)
        })
        .unwrap_or_else(|| root.join("data"))
}

fn settings_path(channel: Channel) -> Result<PathBuf, AppError> {
    let root = data_base()?.join(channel.name());
    let folder = data_folder(
        &root,
        std::env::var_os("JAN_DATA_FOLDER").map(PathBuf::from),
    );
    Ok(folder.join("settings.json"))
}

fn model(id: &str) -> Value {
    json!({
        "id": id,
        "model": id,
        "name": id,
        "capabilities": ["vision", "tools"],
        "version": "1.0",
        "_userConfiguredCapabilities": true
    })
}

fn provider_settings() -> Value {
    json!([
        {
            "key": "api-key",
            "title": "API Key",
            "description": "The OpenAI API uses API keys for authentication. Visit your [API Keys](https://platform.openai.com/account/api-keys) page to retrieve the API key you'll use in your requests.",
            "controller_type": "input",
            "controller_props": {
                "placeholder": "Insert API Key",
                "value": "",
                "type": "password",
                "input_actions": ["unobscure", "copy"]
            }
        },
        {
            "key": "base-url",
            "title": "Base URL",
            "description": "The base endpoint to use. See the [OpenAI API documentation](https://platform.openai.com/docs/api-reference/chat/create) for more information.",
            "controller_type": "input",
            "controller_props": {
                "placeholder": "https://api.openai.com/v1",
                "value": BASE_URL
            }
        }
    ])
}

fn object<'a>(parent: &'a mut Map<String, Value>, key: &str) -> &'a mut Map<String, Value> {
    let slot = parent.entry(key).or_insert_with(|| json!({}));
    if !slot.is_object() {
        *slot = json!({});
    }
    slot.as_object_mut().expect("an object")
}

fn array<'a>(parent: &'a mut Map<String, Value>, key: &str) -> &'a mut Vec<Value> {
    let slot = parent.entry(key).or_insert_with(|| json!([]));
    if !slot.is_array() {
        *slot = json!([]);
    }
    slot.as_array_mut().expect("an array")
}

fn upsert(list: &mut Vec<Value>, item: Value) {
    match list.iter_mut().find(|entry| entry["id"] == item["id"]) {
        Some(entry) => *entry = item,
        None => list.push(item),
    }
}

/// One persisted store: Jan keeps each value as a JSON-encoded string.
fn decoded(
    settings: &Map<String, Value>,
    key: &str,
    version: u64,
) -> Result<Map<String, Value>, AppError> {
    let value = match settings.get(key) {
        Some(Value::String(text)) => serde_json::from_str(text),
        Some(value) => serde_json::from_value(value.clone()),
        None => {
            return Ok(Map::from_iter([
                ("state".into(), json!({})),
                ("version".into(), json!(version)),
            ]))
        }
    };
    value.map_err(|e| {
        AppError::parse(format!(
            "{key} in the Jan settings is not a JSON object: {e}"
        ))
    })
}

/// Returns true when it selects the default model.
fn merge_provider(store: &mut Map<String, Value>, token: &str) -> bool {
    let state = object(store, "state");
    let providers = array(state, "providers");
    let index = providers
        .iter()
        .position(|entry| {
            entry["provider"]
                .as_str()
                .is_some_and(|name| name.eq_ignore_ascii_case(PROVIDER))
        })
        .unwrap_or_else(|| {
            providers.push(json!({}));
            providers.len() - 1
        });
    let rcp = providers[index].as_object_mut().expect("an object");
    rcp.insert("provider".into(), json!(PROVIDER));
    rcp.insert("active".into(), json!(true));
    rcp.insert("base_url".into(), json!(BASE_URL));
    rcp.insert("api_key".into(), json!(token));
    rcp.insert("settings".into(), provider_settings());
    let models = array(rcp, "models");
    for id in MODELS {
        upsert(models, model(id));
    }
    array(state, "deletedModels").retain(|id| !id.as_str().is_some_and(|id| MODELS.contains(&id)));
    if !state.get("selectedModel").is_none_or(Value::is_null) {
        return false;
    }
    state.insert("selectedProvider".into(), json!(PROVIDER));
    state.insert("selectedModel".into(), model(DEFAULT_MODEL));
    true
}

fn merge_favorites(store: &mut Map<String, Value>) {
    let favorites = array(object(store, "state"), "favoriteModels");
    for id in MODELS {
        upsert(favorites, model(id));
    }
}

fn configure_in(
    path: &Path,
    token: &str,
    fresh_install: bool,
) -> Result<ConfigureJanOutcome, AppError> {
    let existing = match std::fs::read_to_string(path) {
        Ok(text) => Some(text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(AppError::io(format!("cannot read {}: {e}", path.display()))),
    };
    let created = existing.is_none();
    if created && !fresh_install {
        return Err(AppError::new(
            "jan-needs-first-run",
            "Jan has no settings yet. Start Jan once, quit it, then retry.",
        ));
    }
    let mut settings: Map<String, Value> = match &existing {
        Some(text) => serde_json::from_str(text).map_err(|e| {
            AppError::parse(format!("{} is not a JSON object: {e}", path.display()))
        })?,
        None => Map::from_iter([(MIGRATED_KEY.into(), json!("true"))]),
    };
    let mut provider = decoded(&settings, PROVIDER_KEY, 20)?;
    let mut favorites = decoded(&settings, FAVORITES_KEY, 0)?;
    let before = (provider.clone(), favorites.clone());
    let selected_model_set = merge_provider(&mut provider, token);
    merge_favorites(&mut favorites);
    let changed = created || before != (provider.clone(), favorites.clone());

    let mut backup = None;
    if changed {
        settings.insert(
            PROVIDER_KEY.into(),
            Value::String(Value::Object(provider).to_string()),
        );
        settings.insert(
            FAVORITES_KEY.into(),
            Value::String(Value::Object(favorites).to_string()),
        );
        let bak = path.with_extension("json.bak");
        if !created && !bak.exists() {
            std::fs::copy(path, &bak)
                .map_err(|e| AppError::io(format!("cannot write {}: {e}", bak.display())))?;
            set_mode(&bak, 0o600)?;
            backup = Some(bak.display().to_string());
        }
        let text = serde_json::to_string_pretty(&settings)
            .map_err(|e| AppError::parse(format!("cannot serialize the Jan settings: {e}")))?;
        write_private(path, &text)?;
    }
    Ok(ConfigureJanOutcome {
        settings_path: path.display().to_string(),
        created,
        changed,
        backup,
        selected_model_set,
    })
}

/// Atomic, owner-only write.
fn write_private(path: &Path, text: &str) -> Result<(), AppError> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| AppError::io(format!("cannot create {}: {e}", parent.display())))?;
    }
    let temporary = path.with_extension("json.tmp");
    std::fs::write(&temporary, text)
        .map_err(|e| AppError::io(format!("cannot write {}: {e}", temporary.display())))?;
    set_mode(&temporary, 0o600)?;
    std::fs::rename(&temporary, path)
        .map_err(|e| AppError::io(format!("cannot update {}: {e}", path.display())))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(
            Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("fixtures")
                .join(name),
        )
        .unwrap()
    }

    fn scratch(tag: &str) -> PathBuf {
        let dir = util::temp_dir(&format!("jan-test-{tag}")).unwrap();
        dir.join("data/settings.json")
    }

    /// The on-disk file with every string value except the migration flag decoded.
    fn read_decoded(path: &Path) -> Value {
        let mut settings: Map<String, Value> =
            serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        for (key, value) in settings.iter_mut() {
            if let (false, Value::String(text)) = (key == MIGRATED_KEY, &*value) {
                *value = serde_json::from_str(text).unwrap();
            }
        }
        Value::Object(settings)
    }

    fn write_encoded(path: &Path, decoded: Value) {
        let settings: Map<String, Value> = decoded
            .as_object()
            .unwrap()
            .iter()
            .map(|(key, value)| (key.clone(), Value::String(value.to_string())))
            .collect();
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, Value::Object(settings).to_string()).unwrap();
    }

    fn rcp_provider(decoded: &Value) -> Vec<&Value> {
        decoded["model-provider"]["state"]["providers"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|entry| entry["provider"] == "RCP")
            .collect()
    }

    #[test]
    fn selects_the_stable_asset_per_platform() {
        let json = fixture("jan-release.json");
        let pick = |platform, arch| {
            let (suffix, _) = target(platform, arch)?;
            stable_download(&json, suffix).ok()
        };
        let windows = pick("windows", "x86_64").unwrap();
        assert_eq!(windows.name, "Jan_0.8.8_x64-setup.exe");
        assert_eq!(windows.version, "0.8.8");
        assert_eq!(
            windows.url,
            "https://github.com/janhq/jan/releases/download/v0.8.8/Jan_0.8.8_x64-setup.exe"
        );
        assert_eq!(
            windows.sha256.as_deref(),
            Some("08aca371733b76200e44e95d677cdd15e96609f86f919de57b97a5358ca21e9b")
        );
        assert_eq!(
            pick("windows", "aarch64").unwrap().name,
            "Jan_0.8.8_arm64-setup.exe"
        );
        assert_eq!(
            pick("macos", "aarch64").unwrap().name,
            "Jan_0.8.8_universal.dmg"
        );
        assert_eq!(
            pick("macos", "x86_64").unwrap().name,
            "Jan_0.8.8_universal.dmg"
        );
        assert_eq!(
            pick("linux", "x86_64").unwrap().name,
            "Jan_0.8.8_amd64.AppImage"
        );
        assert_eq!(pick("linux", "aarch64"), None);
        assert_eq!(target("linux", "x86_64").unwrap().1, "linux-amd64-appimage");
    }

    #[test]
    fn refuses_a_release_without_the_asset_or_digest() {
        assert_eq!(
            stable_download("{}", "_x64-setup.exe").unwrap_err().kind,
            "parse"
        );
        let no_digest = r#"{"tag_name":"v1","assets":[{"name":"Jan_1_x64-setup.exe","browser_download_url":"https://x"}]}"#;
        assert_eq!(
            stable_download(no_digest, "_x64-setup.exe")
                .unwrap_err()
                .kind,
            "parse"
        );
        let off_host = r#"{"tag_name":"v1","assets":[{"name":"Jan_1_x64-setup.exe","browser_download_url":"https://evil.test/Jan_1_x64-setup.exe","digest":"sha256:00"}]}"#;
        assert_eq!(
            stable_download(off_host, "_x64-setup.exe")
                .unwrap_err()
                .kind,
            "parse"
        );
    }

    #[test]
    fn reads_the_nightly_version_from_the_final_url() {
        let url = reqwest::Url::parse(
            "https://delta.jan.ai/nightly/Jan-nightly_0.8.8-6056_amd64.AppImage",
        )
        .unwrap();
        let download = nightly_download(&url).unwrap();
        assert_eq!(download.version, "0.8.8-6056");
        assert_eq!(download.name, "Jan-nightly_0.8.8-6056_amd64.AppImage");
        assert_eq!(download.sha256, None);
        for bad in [
            "https://delta.jan.ai/nightly/undefined",
            "http://delta.jan.ai/nightly/Jan-nightly_0.8.8-6056_amd64.AppImage",
        ] {
            assert!(
                nightly_download(&reqwest::Url::parse(bad).unwrap()).is_err(),
                "{bad}"
            );
        }
    }

    #[test]
    fn verifies_the_sha256() {
        let path = scratch("sha256").with_file_name("abc");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, "abc").unwrap();
        verify_sha256(
            &path,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        )
        .unwrap();
        assert_eq!(verify_sha256(&path, "00").unwrap_err().kind, "parse");
    }

    #[test]
    fn finds_the_data_folder() {
        let root = scratch("data-folder")
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("Jan");
        assert_eq!(data_folder(&root, None), root.join("data"));
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("settings.json"), r#"{"data_folder":"/srv/jan"}"#).unwrap();
        assert_eq!(data_folder(&root, None), PathBuf::from("/srv/jan"));
        assert_eq!(
            data_folder(&root, Some("/env/jan".into())),
            PathBuf::from("/env/jan")
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn reads_the_installed_version() {
        assert_eq!(
            plist_string_value(
                "<key>CFBundleShortVersionString</key>\n<string>0.8.8</string>",
                "CFBundleShortVersionString"
            )
            .as_deref(),
            Some("0.8.8")
        );
        let appimage = scratch("version").with_file_name("Jan.AppImage");
        std::fs::create_dir_all(appimage.parent().unwrap()).unwrap();
        assert_eq!(installed_version(Channel::Stable, &appimage), None);
        std::fs::write(appimage.with_extension("version"), "0.8.8\n").unwrap();
        assert_eq!(
            installed_version(Channel::Stable, &appimage).as_deref(),
            Some("0.8.8")
        );
    }

    #[test]
    fn builds_the_desktop_entry() {
        assert_eq!(
            desktop_entry("Jan-nightly", Path::new("/home/u/Applications/Jan-nightly.AppImage"), "/i/jan-nightly.png"),
            "[Desktop Entry]\nType=Application\nName=Jan-nightly\nExec=\"/home/u/Applications/Jan-nightly.AppImage\"\nIcon=/i/jan-nightly.png\nTerminal=false\nCategories=Utility;\n"
        );
    }

    #[test]
    fn creates_the_fresh_settings_file() {
        let path = scratch("fresh");
        let outcome = configure_in(&path, "sk-test", true).unwrap();
        assert!(outcome.created && outcome.changed && outcome.selected_model_set);
        assert_eq!(outcome.backup, None);
        let expected: Value = serde_json::from_str(&fixture("jan-settings-fresh.json")).unwrap();
        assert_eq!(read_decoded(&path), expected);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            assert_eq!(
                std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }

    #[test]
    fn a_second_run_changes_nothing() {
        let path = scratch("second-run");
        configure_in(&path, "sk-test", true).unwrap();
        let first = std::fs::read_to_string(&path).unwrap();
        let outcome = configure_in(&path, "sk-test", false).unwrap();
        assert!(!outcome.changed && !outcome.created && !outcome.selected_model_set);
        assert_eq!(outcome.backup, None);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), first);
        assert!(!path.with_extension("json.bak").exists());
    }

    #[test]
    fn needs_a_first_run_without_settings_on_an_old_install() {
        let path = scratch("first-run");
        assert_eq!(
            configure_in(&path, "sk-test", false).unwrap_err().kind,
            "jan-needs-first-run"
        );
        assert!(!path.exists());
    }

    #[test]
    fn keeps_other_providers_favorites_and_keys() {
        let path = scratch("existing");
        let openai = json!({"provider": "openai", "active": true, "models": [model("gpt-4o")]});
        write_encoded(
            &path,
            json!({
                "theme": {"state": {"dark": true}, "version": 3},
                "model-provider": {"state": {"providers": [openai], "selectedProvider": null, "selectedModel": null, "deletedModels": []}, "version": 7},
                "favorite-models": {"state": {"favoriteModels": [model("gpt-4o")]}, "version": 1}
            }),
        );
        let original = std::fs::read_to_string(&path).unwrap();
        let outcome = configure_in(&path, "sk-test", true).unwrap();
        assert!(outcome.changed && !outcome.created && outcome.selected_model_set);
        assert_eq!(
            outcome.backup,
            Some(path.with_extension("json.bak").display().to_string())
        );
        assert_eq!(
            std::fs::read_to_string(path.with_extension("json.bak")).unwrap(),
            original
        );

        let after = read_decoded(&path);
        assert_eq!(
            after["theme"],
            json!({"state": {"dark": true}, "version": 3})
        );
        assert!(after.get(MIGRATED_KEY).is_none());
        let state = &after["model-provider"]["state"];
        assert_eq!(after["model-provider"]["version"], 7);
        assert_eq!(state["providers"][0], openai);
        assert_eq!(state["selectedModel"]["id"], DEFAULT_MODEL);
        assert_eq!(rcp_provider(&after).len(), 1);
        let favorites: Vec<&Value> = after["favorite-models"]["state"]["favoriteModels"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| &entry["id"])
            .collect();
        assert_eq!(
            favorites,
            [
                "gpt-4o",
                "epfl-aiaas/small",
                "epfl-aiaas/large",
                "epfl-aiaas/frontier"
            ]
        );
        assert_eq!(after["favorite-models"]["version"], 1);
    }

    #[test]
    fn updates_an_rcp_provider_in_another_case_and_keeps_the_selection() {
        let path = scratch("other-case");
        let selected = model("gpt-4o");
        write_encoded(
            &path,
            json!({
                "model-provider": {
                    "state": {
                        "providers": [{"provider": "rcp", "api_key": "old", "models": [model("custom"), {"id": "epfl-aiaas/large", "capabilities": []}]}],
                        "selectedProvider": "openai",
                        "selectedModel": selected,
                        "deletedModels": ["epfl-aiaas/large", "other"]
                    },
                    "version": 20
                }
            }),
        );
        let outcome = configure_in(&path, "sk-new", false).unwrap();
        assert!(outcome.changed && !outcome.selected_model_set);

        let after = read_decoded(&path);
        let state = &after["model-provider"]["state"];
        assert_eq!(state["selectedModel"], selected);
        assert_eq!(state["selectedProvider"], "openai");
        assert_eq!(state["deletedModels"], json!(["other"]));
        assert_eq!(state["providers"].as_array().unwrap().len(), 1);
        let rcp = rcp_provider(&after)[0];
        assert_eq!(rcp["api_key"], "sk-new");
        assert_eq!(
            rcp["models"],
            json!([
                model("custom"),
                model("epfl-aiaas/large"),
                model("epfl-aiaas/small"),
                model("epfl-aiaas/frontier")
            ])
        );
    }

    #[test]
    fn makes_the_backup_once() {
        let path = scratch("backup-once");
        write_encoded(&path, json!({"theme": {"state": {}, "version": 0}}));
        let original = std::fs::read_to_string(&path).unwrap();
        assert!(configure_in(&path, "sk-one", false)
            .unwrap()
            .backup
            .is_some());
        let outcome = configure_in(&path, "sk-two", false).unwrap();
        assert!(outcome.changed);
        assert_eq!(outcome.backup, None);
        assert_eq!(
            std::fs::read_to_string(path.with_extension("json.bak")).unwrap(),
            original
        );
        assert_eq!(rcp_provider(&read_decoded(&path))[0]["api_key"], "sk-two");
    }
}
