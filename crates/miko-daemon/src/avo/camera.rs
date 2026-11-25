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
}

impl Set {
    pub(super) fn sources(self) -> MikoResult<Cameras> {
        fn file(source: Source, path: Option<PathBuf>) -> MikoResult<Option<CameraFile>> {
            let extensions: &[&str] = match source {
                Source::Default | Source::None => return Ok(None),
                Source::Image => &["jpg", "jpeg", "png"],
                Source::Video => &["mp4", "mov"],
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
        let external = !matches!((self.back, self.front), (Source::Default, Source::Default));
        Ok(Cameras {
            back: file(self.back, self.back_file)?,
            front: file(self.front, self.front_file)?,
            external,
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
