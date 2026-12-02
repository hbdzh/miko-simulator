use std::path::PathBuf;

use miko_backend::avo::CameraFile;
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Copy, Default, Deserialize, Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum Source {
    #[default]
    Default,
    None,
    Image,
    Video,
    Mac,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub(super) struct Cameras {
    back: Option<CameraFile>,
    front: Option<CameraFile>,
    external: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Set {
    pub device: String,
    back: Source,
    front: Source,
    back_file: Option<PathBuf>,
    front_file: Option<PathBuf>,
    /// The macOS camera unique ID. Omit to use the Mac's default camera.
    back_device: Option<String>,
    /// The macOS camera unique ID. Omit to use the Mac's default camera.
    front_device: Option<String>,
}

impl Set {
    pub(super) fn sources(self) -> MikoResult<Cameras> {
        fn camera(
            source: Source,
            path: Option<PathBuf>,
            device: Option<String>,
        ) -> MikoResult<Option<CameraFile>> {
            let extensions: &[&str] = match source {
                Source::Default | Source::None => return Ok(None),
                Source::Image => &["jpg", "jpeg", "png"],
                Source::Video => &["mp4", "mov"],
                Source::Mac => return Ok(Some(CameraFile::Mac(device.unwrap_or_default()))),
            };
            let path = path.ok_or_else(|| MikoError::usage("select a camera source file"))?;
            let valid_type = path
                .extension()
                .and_then(|ext| ext.to_str())
                .is_some_and(|ext| extensions.iter().any(|kind| ext.eq_ignore_ascii_case(kind)));
            if !valid_type || !path.is_file() {
                return Err(MikoError::usage(
                    "select a readable JPG, PNG, MP4 or MOV camera source",
                ));
            }
            let path = path
                .canonicalize()
                .map_err(|e| MikoError::usage(format!("opening camera source: {e}")))?;
            Ok(Some(match source {
                Source::Image => CameraFile::Image(path),
                _ => CameraFile::Video(path),
            }))
        }
        let back_default = matches!(self.back, Source::Default);
        let front_default = matches!(self.front, Source::Default);
        if back_default != front_default {
            return Err(MikoError::usage(
                "choose system defaults for both cameras, or a custom source or None for each camera",
            ));
        }
        Ok(Cameras {
            back: camera(self.back, self.back_file, self.back_device)?,
            front: camera(self.front, self.front_file, self.front_device)?,
            external: !back_default,
        })
    }
}

impl Cameras {
    pub(super) fn launch(&self) -> Option<[Option<CameraFile>; 2]> {
        self.external
            .then(|| [self.back.clone(), self.front.clone()])
    }

    pub(super) fn response(&self) -> Value {
        fn source(external: bool, file: &Option<CameraFile>) -> String {
            match file {
                Some(CameraFile::Image(path)) => format!("imagefile:{}", path.display()),
                Some(CameraFile::Video(path)) => format!("videofile:{}", path.display()),
                Some(CameraFile::Mac(id)) => format!("mac:{id}"),
                None if external => "none".into(),
                None => "default".into(),
            }
        }
        json!({
            "back": source(self.external, &self.back),
            "front": source(self.external, &self.front),
        })
    }
}
