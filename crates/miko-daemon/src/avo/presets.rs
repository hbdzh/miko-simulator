use super::*;

impl DeviceProfile {
    fn dimensions(self) -> (u32, u32) {
        match self {
            Self::Cuttlefish => (720, 1280),
            Self::Pixel7 => (1080, 1920),
            Self::PixelTablet => (1600, 1000),
        }
    }
}

pub(super) fn list() -> Value {
    let defaults = Hardware::default();
    let presets = [
        (DeviceProfile::Cuttlefish, "Cuttlefish", "phone"),
        (DeviceProfile::Pixel7, "Pixel 7", "phone"),
        (DeviceProfile::PixelTablet, "Pixel Tablet", "tablet"),
    ];
    let items = presets.map(|(profile, title, form_factor)| {
        let (width, height) = profile.dimensions();
        json!({
            "id": profile, "name": title, "form_factor": form_factor,
            "width": width, "height": height, "ram_mb": defaults.memory_mib,
            "cpus": defaults.cpus, "audio": defaults.audio_enabled, "data_mb": DEFAULT_STORAGE
        })
    });
    json!(items)
}

const DEFAULT_STORAGE: u32 = 8192;

pub(super) fn generated_id(title: &str) -> MikoResult<String> {
    if title.trim().is_empty() {
        return Err(MikoError::usage("display name is required"));
    }
    if title.is_ascii() {
        let slug: String = title
            .bytes()
            .take(48)
            .map(|b| {
                if b.is_ascii_alphanumeric() || b == b'_' {
                    char::from(b.to_ascii_lowercase())
                } else {
                    '-'
                }
            })
            .collect();
        let slug = slug.trim_matches(['-', '_']);
        if !slug.is_empty() {
            return Ok(slug.to_owned());
        }
    }
    Ok(format!(
        "device-{}",
        &Uuid::new_v4().simple().to_string()[..8]
    ))
}

#[derive(Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(super) enum RootMode {
    None,
    Adb,
    Magisk,
}

impl RootMode {
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Adb => "adb",
            Self::Magisk => "magisk",
        }
    }

    pub(super) fn from_str(value: &str) -> Self {
        match value.trim() {
            "adb" => Self::Adb,
            "magisk" => Self::Magisk,
            _ => Self::None,
        }
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct FromProfile {
    name: String,
    image: PathBuf,
    #[serde(default)]
    profile: DeviceProfile,
    width: Option<u32>,
    height: Option<u32>,
    cpus: Option<u8>,
    ram_mb: Option<u32>,
    density: Option<u32>,
    data_mb: Option<u32>,
    audio: Option<bool>,
    root_mode: Option<RootMode>,
    #[serde(default)]
    agent_owned: bool,
    adb_path: Option<PathBuf>,
    runtime_app: Option<PathBuf>,
}

impl FromProfile {
    pub(super) fn create(self, default_root: RootMode) -> MikoResult<Create> {
        let (width, height) = self.profile.dimensions();
        let defaults = Hardware::default();
        let root_mode = self.root_mode.unwrap_or(default_root);
        Ok(Create {
            device: generated_id(&self.name)?,
            display_name: Some(self.name),
            image_dir: self.image,
            runtime_app: self.runtime_app,
            adb_path: self.adb_path,
            agent_owned: self.agent_owned,
            hardware: Hardware {
                profile: self.profile,
                width: self.width.unwrap_or(width),
                height: self.height.unwrap_or(height),
                cpus: self.cpus.unwrap_or(defaults.cpus),
                memory_mib: self.ram_mb.unwrap_or(defaults.memory_mib),
                density: self.density.unwrap_or(defaults.density),
                audio_enabled: self.audio.unwrap_or(defaults.audio_enabled),
                data_mib: Some(self.data_mb.unwrap_or(DEFAULT_STORAGE)),
            },
            sync_mac_environment: false,
            host_web_links: None,
            root_enabled: matches!(root_mode, RootMode::Magisk),
            shell_root: matches!(root_mode, RootMode::Adb),
        })
    }
}
