//! `cargo xtask release`: build the sole SwiftUI/AppKit GUI, Rust helpers,
//! miko simulator.app, the arm64 DMG, MCP bundle and checksums.
//!
//! `--rehearsal` signs ad-hoc, scans and verifies an isolated install, and
//! writes evidence without publishing or touching real user data. Developer ID
//! signing/notarization remain explicitly unverified until wired for all helpers.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime};

use anyhow::{Context, Result, bail};
use serde_json::Value;

use crate::{cargo, workspace_root};

const USAGE: &str = "\
usage: cargo xtask release [--dry-run] [--scan] [--out <dir>] [--rehearsal] [--preflight]
                           [--with-image | --all-editions] [--image-source <path>]

  --preflight          check whether formal release is permitted; build nothing
  --dry-run            build and package locally with ad-hoc signing; never publish
  --scan               reject unexpected Android system images, APKs and SDK files
  --out DIR            output directory (default: <target>/release-artifacts; with
                       --rehearsal: <target>/release-rehearsal)
  --rehearsal          local rehearsal of the SwiftUI release chain: implies --scan,
                       signs ad-hoc only, runs the mount/signature/scan/CLI/
                       isolated-launch/uninstall checks and writes report.md;
                       nothing is published
  --with-image         build the offline edition bundling Android 15 Cuttlefish arm64
                       (`miko-simulator-<version>-android15-arm64.dmg`)
  --all-editions       build both the standard edition and the bundled-image edition
  --image-source PATH  local unpacked Cuttlefish Android 15 image dir or zip archive
                       to bundle (defaults to downloading build 13455678)";

const IMAGE_API: &str = "https://androidbuild-pa.googleapis.com/v4";
// Public Android Build API key used by Google's Cuttlefish tool.
const IMAGE_KEY: &str = "AIzaSyBIelMvbjtNkpa5O96eqbm_IuSUA5WsO14";
const IMAGE_TARGET: &str = "aosp_cf_arm64_only_phone-userdebug";
const IMAGE_BUILD: &str = "13455678";
const IMAGE_VERSION: &str = "15";
const IMAGE_API_LEVEL: u64 = 35;
const IMAGE_SIZE_BYTES: u64 = 956_957_735;
const IMAGE_MD5: &str = "73780ffc96bc2419ead14a21c3682974";
const IMAGE_FILES: &[&str] = &[
    "boot.img",
    "init_boot.img",
    "vendor_boot.img",
    "super.img",
    "userdata.img",
    "vbmeta.img",
    "vbmeta_system.img",
    "vbmeta_system_dlkm.img",
    "vbmeta_vendor_dlkm.img",
    "android-info.txt",
    "fastboot-info.txt",
    "cuttlefish_example_custom.img",
];
const REQUIRED_IMAGE_FILES: &[&str] = &[
    "boot.img",
    "init_boot.img",
    "vendor_boot.img",
    "super.img",
    "userdata.img",
    "vbmeta.img",
];
const BUNDLED_IMAGE_RESOURCE_DIR: &str = "miko simulator.app/Contents/Resources/bundled-image";

/// Env var with the Developer ID identity, e.g.
/// `Developer ID Application: Name (TEAMID)` (Phase 12b).
const SIGNING_IDENTITY_ENV: &str = "MIKO_SIGNING_IDENTITY";
const GRAPHICS_LIBRARIES: &[(&str, &str)] = &[
    ("lib64/libgfxstream_backend.dylib", "../../.."),
    ("lib64/vulkan/libvulkan.dylib", "../../../.."),
    ("lib64/vulkan/libMoltenVK.dylib", "../../../.."),
];
const GRAPHICS_RESOURCES: &[&str] = &["lib64/vulkan/MoltenVK_icd.json", "source.properties"];

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
enum Edition {
    #[default]
    Standard,
    WithImage,
    All,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TargetEdition {
    Standard,
    WithImage,
}

impl TargetEdition {
    fn tag(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::WithImage => "android15",
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::Standard => "Standard (no bundled image)",
            Self::WithImage => "Offline (bundled Android 15 image)",
        }
    }

    fn dmg_name(self, version: &str) -> String {
        match self {
            Self::Standard => format!("miko-simulator-{version}-arm64.dmg"),
            Self::WithImage => format!("miko-simulator-{version}-android15-arm64.dmg"),
        }
    }
}

#[derive(Debug, Default, PartialEq)]
struct Options {
    preflight: bool,
    dry_run: bool,
    scan: bool,
    out: Option<PathBuf>,
    rehearsal: bool,
    edition: Edition,
    image_source: Option<PathBuf>,
    help: bool,
}

fn parse_args(args: &[String]) -> Result<Options> {
    let mut opts = Options::default();
    let mut saw_with_image = false;
    let mut saw_all_editions = false;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--preflight" => opts.preflight = true,
            "--dry-run" => opts.dry_run = true,
            "--scan" => opts.scan = true,
            "--out" => {
                let dir = it.next().context("--out needs a directory")?;
                opts.out = Some(PathBuf::from(dir));
            }
            "--rehearsal" => opts.rehearsal = true,
            "--with-image" => {
                saw_with_image = true;
                opts.edition = Edition::WithImage;
            }
            "--all-editions" => {
                saw_all_editions = true;
                opts.edition = Edition::All;
            }
            "--image-source" => {
                let path = it
                    .next()
                    .context("--image-source needs a directory or zip")?;
                opts.image_source = Some(PathBuf::from(path));
            }
            "-h" | "--help" => opts.help = true,
            other => bail!("unknown argument `{other}`\n{USAGE}"),
        }
    }
    if saw_with_image && saw_all_editions {
        bail!("--with-image and --all-editions cannot be used together");
    }
    if opts.image_source.is_some() && opts.edition == Edition::Standard {
        bail!("--image-source requires --with-image or --all-editions");
    }
    if opts.preflight
        && (opts.dry_run
            || opts.scan
            || opts.out.is_some()
            || opts.rehearsal
            || opts.edition != Edition::Standard
            || opts.image_source.is_some())
    {
        bail!("--preflight cannot be combined with build options");
    }
    Ok(opts)
}

pub fn run(args: &[String]) -> Result<()> {
    let mut opts = parse_args(args)?;
    if opts.help {
        println!("{USAGE}");
        return Ok(());
    }
    if opts.preflight {
        if !cfg!(all(target_os = "macos", target_arch = "aarch64")) {
            bail!("Miko's packaged client requires Apple Silicon macOS");
        }
        let version = workspace_version()?;
        if version != "0.17.0" {
            bail!("bundled runtime distribution has not been approved for {version}");
        }
        return Ok(());
    }
    if !cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        bail!("release builds the macOS app and DMG; run it on macOS (D15)");
    }
    if opts.rehearsal {
        opts.scan = true;
    }
    let root = workspace_root();
    let version = workspace_version()?;
    let target = target_dir(&root);
    let out = output_dir(&root, &target, &opts);
    println!("xtask: release {version} → {}", out.display());
    println!("xtask: GUI: SwiftUI device center");
    if opts.rehearsal {
        println!(
            "xtask: rehearsal: implies --scan, signs ad-hoc only, writes only under the output directory and publishes nothing"
        );
    }
    run_swiftui(&root, &target, &out, &version, &opts)
}

/// The SwiftUI release path (`cargo xtask release`), and its local rehearsal.
fn run_swiftui(
    root: &Path,
    target: &Path,
    out: &Path,
    version: &str,
    opts: &Options,
) -> Result<()> {
    let bin = target.join("release");
    crate::run(
        &cargo(),
        &[
            "build",
            "--release",
            "--locked",
            "-p",
            "miko",
            "-p",
            "miko-swiftui-bridge",
        ],
    )?;
    for helper in ["miko", "miko-center-bridge"] {
        let path = bin.join(helper);
        if !path.is_file() {
            bail!("cargo build did not produce {}", path.display());
        }
    }
    println!("xtask: building the SwiftUI center with `swiftc -O`");
    crate::run(
        "bash",
        &[&path_str(&root.join("apps/miko-swiftui/build-release.sh"))?],
    )?;
    let center = target.join("swiftui-center-release/Miko");
    if !center.is_file() {
        bail!(
            "apps/miko-swiftui/build-release.sh did not produce {}",
            center.display()
        );
    }

    if out.exists() {
        std::fs::remove_dir_all(out).with_context(|| format!("clearing {}", out.display()))?;
    }
    std::fs::create_dir_all(out).with_context(|| format!("creating {}", out.display()))?;

    let bundled = if opts.edition != Edition::Standard {
        Some(prepare_bundled_image(target, opts.image_source.as_deref())?)
    } else {
        None
    };

    let editions: &[TargetEdition] = match opts.edition {
        Edition::Standard => &[TargetEdition::Standard],
        Edition::WithImage => &[TargetEdition::WithImage],
        Edition::All => &[TargetEdition::Standard, TargetEdition::WithImage],
    };

    let identity = std::env::var(SIGNING_IDENTITY_ENV).ok();
    let signing = signing_mode(identity.as_deref(), opts.dry_run, opts.rehearsal);

    let mcpb_name = format!("miko-mcp-{version}-darwin-arm64.mcpb");
    let mcpb_dir = out.join("mcpb");
    pack_mcpb(
        root,
        &bin.join("miko"),
        &mcpb_dir,
        &out.join(&mcpb_name),
        version,
    )?;
    let mut mcpb_findings = Vec::new();
    if opts.scan {
        mcpb_findings.extend(scan_tree(&mcpb_dir)?);
    }
    std::fs::remove_dir_all(&mcpb_dir).ok();
    if !mcpb_findings.is_empty() {
        for f in &mcpb_findings {
            println!("xtask: scan: {}: {}", f.path.display(), f.reason);
        }
        bail!(
            "{} forbidden file(s) in the MCP bundle",
            mcpb_findings.len()
        );
    }

    let mut sum_files = Vec::new();
    let mut dmg_paths = Vec::new();
    let mut combined_evidence = Evidence::default();

    for &edition in editions {
        let staging = out.join(format!("staging-{}", edition.tag()));
        let app = staging.join("miko simulator.app");
        assemble_swiftui_app(root, &bin, &center, &app, version)?;
        assemble_avo_runtime(root, target, &app)?;
        if edition == TargetEdition::WithImage {
            let image = bundled.as_ref().context("bundled image metadata missing")?;
            assemble_bundled_image(&app, image)?;
        }
        sign_swiftui(root, &app, &signing)?;
        std::os::unix::fs::symlink("/Applications", staging.join("Applications"))
            .context("linking /Applications into the DMG")?;

        let dmg_name = edition.dmg_name(version);
        let dmg = out.join(&dmg_name);
        create_dmg(&dmg, &staging, version)?;

        let mut findings = Vec::new();
        let allow_bundled = edition == TargetEdition::WithImage;
        if opts.scan {
            findings.extend(scan_tree_with_options(&app, allow_bundled)?);
        }
        let mountpoint = PathBuf::from("/tmp").join(format!(
            "miko-release-mnt-{}-{}",
            std::process::id(),
            edition.tag()
        ));
        let evidence = verify_swiftui_dmg(
            &dmg,
            &mountpoint,
            version,
            opts.scan,
            opts.rehearsal,
            allow_bundled,
        )?;
        if !findings.is_empty() {
            for f in &findings {
                println!("xtask: scan: {}: {}", f.path.display(), f.reason);
            }
            bail!(
                "{} forbidden file(s) in the {} release artifacts",
                findings.len(),
                edition.tag()
            );
        }
        std::fs::remove_dir_all(&staging).ok();

        combined_evidence.line("Edition", format!("### {} (`{dmg_name}`)", edition.label()));
        for (title, lines) in evidence.blocks {
            for line in lines {
                combined_evidence.line(title, line);
            }
        }
        for line in evidence.unverified {
            if !combined_evidence.unverified.contains(&line) {
                combined_evidence.unverified(line);
            }
        }
        sum_files.push(dmg_name);
        dmg_paths.push(dmg);
    }

    sum_files.push(mcpb_name);
    let mut shasum_args = vec!["-a", "256"];
    shasum_args.extend(sum_files.iter().map(String::as_str));
    let sums = tool_output("shasum", &shasum_args, out)?;
    std::fs::write(out.join("SHA256SUMS.txt"), &sums)?;
    std::fs::write(out.join("VERSION"), format!("{version}\n"))?;
    print!("{sums}");
    if opts.scan {
        println!("xtask: scan ok ({} edition(s) verified)", editions.len());
    }
    if opts.rehearsal {
        let artifacts = artifacts_from_sums(out, &sums)?;
        let report = out.join("report.md");
        write_rehearsal_report(out, version, &artifacts, &combined_evidence)?;
        println!("xtask: rehearsal ok: report {}", report.display());
    } else {
        for (title, lines) in &combined_evidence.blocks {
            println!("xtask: {title}: {} check(s) passed", lines.len());
        }
    }
    for dmg in dmg_paths {
        println!("xtask: release ok: {}", dmg.display());
    }
    Ok(())
}

struct BundledImage {
    zip: PathBuf,
    manifest: PathBuf,
    build_prop: Option<PathBuf>,
}

fn verify_zip_contains_cuttlefish_images(zip_path: &Path) -> Result<()> {
    let file =
        std::fs::File::open(zip_path).with_context(|| format!("opening {}", zip_path.display()))?;
    let mut zip = zip::ZipArchive::new(file)
        .with_context(|| format!("reading zip {}", zip_path.display()))?;
    for required in REQUIRED_IMAGE_FILES {
        if zip.by_name(required).is_err() {
            bail!(
                "image archive {} is missing required partition `{required}`",
                zip_path.display()
            );
        }
    }
    Ok(())
}

fn read_image_metadata(dir: &Path) -> Result<(String, String, u64)> {
    let manifest_path = dir.join("manifest.json");
    if manifest_path.is_file() {
        let raw = std::fs::read(&manifest_path)
            .with_context(|| format!("reading {}", manifest_path.display()))?;
        let val: Value = serde_json::from_slice(&raw)
            .with_context(|| format!("parsing {}", manifest_path.display()))?;
        if let (Some(build), Some(version), Some(api)) = (
            val.get("build").and_then(Value::as_str),
            val.get("version").and_then(Value::as_str),
            val.get("api").and_then(Value::as_u64),
        ) {
            return Ok((build.to_owned(), version.to_owned(), api));
        }
    }
    let prop_path = dir.join("build.prop");
    if prop_path.is_file() {
        let props = std::fs::read_to_string(&prop_path)?;
        let prop = |key: &str| props.lines().find_map(|line| line.strip_prefix(key));
        let version = prop("ro.build.version.release=")
            .unwrap_or(IMAGE_VERSION)
            .trim()
            .to_owned();
        let api = prop("ro.build.version.sdk=")
            .and_then(|v| v.trim().parse::<u64>().ok())
            .unwrap_or(IMAGE_API_LEVEL);
        let build = prop("ro.build.version.incremental=")
            .map(|v| v.trim().to_owned())
            .unwrap_or_else(|| IMAGE_BUILD.to_owned());
        return Ok((build, version, api));
    }
    Ok((
        IMAGE_BUILD.to_owned(),
        IMAGE_VERSION.to_owned(),
        IMAGE_API_LEVEL,
    ))
}

fn prepare_bundled_image(target: &Path, source: Option<&Path>) -> Result<BundledImage> {
    let cache = target.join(format!(
        "release-image-cache/android-{IMAGE_VERSION}-{IMAGE_BUILD}"
    ));
    std::fs::create_dir_all(&cache)?;

    if let Some(src) = source {
        if src.is_dir() {
            for required in REQUIRED_IMAGE_FILES {
                if !src.join(required).is_file() {
                    bail!(
                        "image directory {} is missing required file `{required}`",
                        src.display()
                    );
                }
            }
            let (build, version, api) = read_image_metadata(src)?;
            if api != IMAGE_API_LEVEL {
                bail!("bundled image must be Android 15 (API {IMAGE_API_LEVEL}), found API {api}");
            }
            let cached_zip = target.join(format!(
                "release-image-cache/android-{version}-{build}/image.zip"
            ));
            let cached_manifest = target.join(format!(
                "release-image-cache/android-{version}-{build}/manifest.json"
            ));
            let cached_prop = target.join(format!(
                "release-image-cache/android-{version}-{build}/build.prop"
            ));
            std::fs::create_dir_all(cached_zip.parent().context("invalid cache dir")?)?;
            if !cached_zip.is_file() || verify_zip_contains_cuttlefish_images(&cached_zip).is_err()
            {
                println!(
                    "xtask: packing bundled Android {version} image from {}",
                    src.display()
                );
                let tmp_zip = cached_zip.with_extension("zip.part");
                let _ = std::fs::remove_file(&tmp_zip);
                let mut cmd = Command::new("/usr/bin/zip");
                cmd.arg("-q").arg("-j").arg(&tmp_zip);
                let mut any_file = false;
                for name in IMAGE_FILES {
                    let path = src.join(name);
                    if path.is_file() {
                        cmd.arg(path);
                        any_file = true;
                    }
                }
                if !any_file {
                    bail!("no Cuttlefish image files found in {}", src.display());
                }
                let status = cmd
                    .status()
                    .context("running /usr/bin/zip for bundled image")?;
                if !status.success() {
                    let _ = std::fs::remove_file(&tmp_zip);
                    bail!("/usr/bin/zip failed with {status}");
                }
                verify_zip_contains_cuttlefish_images(&tmp_zip)?;
                std::fs::rename(&tmp_zip, &cached_zip)?;
            }
            let manifest_json = serde_json::json!({
                "build": build,
                "version": version,
                "api": api,
                "source": "AOSP Android Build"
            });
            std::fs::write(&cached_manifest, serde_json::to_vec_pretty(&manifest_json)?)?;
            let build_prop = if src.join("build.prop").is_file() {
                copy(&src.join("build.prop"), &cached_prop)?;
                Some(cached_prop)
            } else {
                None
            };
            return Ok(BundledImage {
                zip: cached_zip,
                manifest: cached_manifest,
                build_prop,
            });
        }
        if src.is_file() {
            verify_zip_contains_cuttlefish_images(src)?;
            let parent = src.parent().unwrap_or(src);
            let (build, version, api) = read_image_metadata(parent)?;
            if api != IMAGE_API_LEVEL {
                bail!("bundled image must be Android 15 (API {IMAGE_API_LEVEL}), found API {api}");
            }
            let cached_manifest = cache.join("manifest.json");
            let manifest_json = serde_json::json!({
                "build": build,
                "version": version,
                "api": api,
                "source": "AOSP Android Build"
            });
            std::fs::write(&cached_manifest, serde_json::to_vec_pretty(&manifest_json)?)?;
            let build_prop = if parent.join("build.prop").is_file() {
                Some(parent.join("build.prop"))
            } else {
                None
            };
            return Ok(BundledImage {
                zip: src.to_path_buf(),
                manifest: cached_manifest,
                build_prop,
            });
        }
        bail!("--image-source `{}` does not exist", src.display());
    }

    let cached_zip = cache.join("image.zip");
    let cached_manifest = cache.join("manifest.json");
    let cached_prop = cache.join("build.prop");
    let already_cached = cached_zip.is_file()
        && std::fs::metadata(&cached_zip).is_ok_and(|m| m.len() == IMAGE_SIZE_BYTES)
        && tool_output("/sbin/md5", &["-q", &path_str(&cached_zip)?], &cache)
            .is_ok_and(|s| s.trim().eq_ignore_ascii_case(IMAGE_MD5))
        && cached_manifest.is_file();

    if !already_cached {
        println!(
            "xtask: downloading official Android {IMAGE_VERSION} Cuttlefish image ({IMAGE_BUILD})"
        );
        let prop_url = fetch_signed_artifact_url(IMAGE_BUILD, "build.prop")?;
        let tmp_prop = cache.join("build.prop.part");
        download_https(&prop_url, &tmp_prop)?;
        std::fs::rename(&tmp_prop, &cached_prop)?;

        let artifact = format!("aosp_cf_arm64_only_phone-img-{IMAGE_BUILD}.zip");
        let zip_url = fetch_signed_artifact_url(IMAGE_BUILD, &artifact)?;
        let tmp_zip = cache.join("image.zip.part");
        download_https(&zip_url, &tmp_zip)?;
        let actual_size = std::fs::metadata(&tmp_zip)?.len();
        if actual_size != IMAGE_SIZE_BYTES {
            let _ = std::fs::remove_file(&tmp_zip);
            bail!("downloaded image size {actual_size} != expected {IMAGE_SIZE_BYTES}");
        }
        let md5 = tool_output("/sbin/md5", &["-q", &path_str(&tmp_zip)?], &cache)?;
        if !md5.trim().eq_ignore_ascii_case(IMAGE_MD5) {
            let _ = std::fs::remove_file(&tmp_zip);
            bail!(
                "downloaded image md5 {} != expected {IMAGE_MD5}",
                md5.trim()
            );
        }
        verify_zip_contains_cuttlefish_images(&tmp_zip)?;
        std::fs::rename(&tmp_zip, &cached_zip)?;
        let manifest_json = serde_json::json!({
            "build": IMAGE_BUILD,
            "version": IMAGE_VERSION,
            "api": IMAGE_API_LEVEL,
            "source": "AOSP Android Build"
        });
        std::fs::write(&cached_manifest, serde_json::to_vec_pretty(&manifest_json)?)?;
    }

    Ok(BundledImage {
        zip: cached_zip,
        manifest: cached_manifest,
        build_prop: cached_prop.is_file().then_some(cached_prop),
    })
}

fn fetch_signed_artifact_url(build: &str, artifact: &str) -> Result<String> {
    let url = format!(
        "{IMAGE_API}/builds/{build}/{IMAGE_TARGET}/attempts/latest/artifacts/{artifact}/url"
    );
    let out = Command::new("/usr/bin/curl")
        .args([
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "20",
            "--max-time",
            "45",
            "-H",
            &format!("X-goog-api-key: {IMAGE_KEY}"),
            &url,
        ])
        .output()
        .context("running curl for Android Build API")?;
    if !out.status.success() {
        bail!(
            "Android Build API request failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    let body: Value = serde_json::from_slice(&out.stdout)
        .context("parsing Android Build API signedUrl response")?;
    body["signedUrl"]
        .as_str()
        .filter(|s| s.starts_with("https://"))
        .map(str::to_owned)
        .context("Android Build API response missing HTTPS signedUrl")
}

fn download_https(url: &str, dest: &Path) -> Result<()> {
    let status = Command::new("/usr/bin/curl")
        .args([
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "20",
            "--retry",
            "2",
            "--output",
        ])
        .arg(dest)
        .arg(url)
        .status()
        .context("running curl download")?;
    if !status.success() {
        let _ = std::fs::remove_file(dest);
        bail!("curl download failed with {status}");
    }
    Ok(())
}

fn assemble_bundled_image(app: &Path, image: &BundledImage) -> Result<()> {
    let dir = app.join("Contents/Resources/bundled-image");
    std::fs::create_dir_all(&dir)?;
    copy(&image.zip, &dir.join("image.zip"))?;
    copy(&image.manifest, &dir.join("manifest.json"))?;
    if let Some(prop) = &image.build_prop {
        copy(prop, &dir.join("build.prop"))?;
    }
    Ok(())
}

fn output_dir(root: &Path, target: &Path, opts: &Options) -> PathBuf {
    if let Some(out) = &opts.out {
        return if out.is_absolute() {
            out.clone()
        } else {
            root.join(out)
        };
    }
    if opts.rehearsal {
        target.join("release-rehearsal")
    } else {
        target.join("release-artifacts")
    }
}

fn create_dmg(dmg: &Path, staging: &Path, version: &str) -> Result<()> {
    let volume = format!("miko simulator {version}");
    let srcfolder = path_str(staging)?;
    let dmg_path = path_str(dmg)?;
    // `hdiutil create` sometimes fails with "Resource busy" on GitHub's macOS
    // runners (v0.3.0's release did), while something briefly holds the new
    // image. It succeeds when run again.
    retry(3, Duration::from_secs(10), || {
        tool(
            "hdiutil",
            &[
                "create",
                "-volname",
                &volume,
                "-srcfolder",
                &srcfolder,
                "-fs",
                "APFS",
                "-format",
                "UDZO",
                "-ov",
                &dmg_path,
            ],
        )
    })
}

fn path_str(p: &Path) -> Result<String> {
    p.to_str()
        .map(str::to_owned)
        .with_context(|| format!("non-UTF-8 path {}", p.display()))
}

pub(crate) fn target_dir(root: &Path) -> PathBuf {
    match std::env::var_os("CARGO_TARGET_DIR").map(PathBuf::from) {
        Some(dir) if dir.is_absolute() => dir,
        Some(dir) => root.join(dir),
        None => root.join("target"),
    }
}

/// The version of the `miko` package (the workspace version).
fn workspace_version() -> Result<String> {
    let out = Command::new(cargo())
        .args(["metadata", "--no-deps", "--format-version", "1"])
        .current_dir(workspace_root())
        .output()
        .context("running cargo metadata")?;
    if !out.status.success() {
        bail!("cargo metadata failed");
    }
    let meta: serde_json::Value = serde_json::from_slice(&out.stdout)?;
    meta["packages"]
        .as_array()
        .and_then(|pkgs| pkgs.iter().find(|p| p["name"] == "miko"))
        .and_then(|p| p["version"].as_str())
        .map(str::to_owned)
        .context("package `miko` not found in cargo metadata")
}

fn tool(program: &str, args: &[&str]) -> Result<()> {
    crate::run(program, args)
}

/// Runs `f` up to `attempts` times, waiting `delay` between tries, and
/// returns the first success or the last error.
fn retry<T>(
    attempts: u32,
    delay: std::time::Duration,
    mut f: impl FnMut() -> Result<T>,
) -> Result<T> {
    let mut tried = 1;
    loop {
        match f() {
            Ok(v) => return Ok(v),
            Err(e) if tried >= attempts => return Err(e),
            Err(e) => {
                eprintln!("xtask: attempt {tried} of {attempts} failed ({e:#}); retrying");
                std::thread::sleep(delay);
                tried += 1;
            }
        }
    }
}

fn tool_output(program: &str, args: &[&str], dir: &Path) -> Result<String> {
    let out = Command::new(program)
        .args(args)
        .current_dir(dir)
        .output()
        .with_context(|| format!("running {program}"))?;
    if !out.status.success() {
        bail!(
            "`{program} {}` failed: {}",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn copy(from: &Path, to: &Path) -> Result<()> {
    if let Some(dir) = to.parent() {
        std::fs::create_dir_all(dir)?;
    }
    std::fs::copy(from, to)
        .with_context(|| format!("copying {} to {}", from.display(), to.display()))?;
    Ok(())
}

pub(crate) fn assemble_avo_runtime(root: &Path, target: &Path, app: &Path) -> Result<()> {
    let avo = std::env::var_os("MIKO_AVO_SOURCE")
        .map(PathBuf::from)
        .unwrap_or_else(|| root.with_file_name("avo"));
    let manifest = avo.join("engine/hvf/Cargo.toml");
    require_file(&manifest, "Avo engine sources (MIKO_AVO_SOURCE)")?;
    let graphics = std::env::var_os("MIKO_GFXSTREAM_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| avo.join("build/gfxstream"));
    for file in GRAPHICS_LIBRARIES
        .iter()
        .map(|(file, _)| file)
        .chain(GRAPHICS_RESOURCES)
    {
        require_file(
            &graphics.join(file),
            "Avo graphics input (MIKO_GFXSTREAM_DIR)",
        )?;
    }
    let platform_tools = std::env::var_os("MIKO_PLATFORM_TOOLS_DIR")
        .map(PathBuf::from)
        .or_else(|| {
            ["ANDROID_HOME", "ANDROID_SDK_ROOT"]
                .into_iter()
                .filter_map(std::env::var_os)
                .map(|path| PathBuf::from(path).join("platform-tools"))
                .find(|path| path.join("adb").is_file())
        })
        .context("set MIKO_PLATFORM_TOOLS_DIR to the macOS Android platform-tools directory")?;
    require_file(&platform_tools.join("adb"), "macOS platform-tools adb")?;

    let avo_target = target.join("avo-runtime");
    let status = Command::new(cargo())
        .args(["rustc", "--locked", "--release", "--manifest-path"])
        .arg(&manifest)
        .arg("--target-dir")
        .arg(&avo_target)
        .args([
            "--target",
            "aarch64-apple-darwin",
            "-p",
            "avo-vmm",
            "--bin",
            "avo-vmm",
            "--",
            "-C",
            "link-arg=-Wl,-rpath,@loader_path/gfxstream/lib64",
            "-C",
            "link-arg=-Wl,-rpath,@loader_path/gfxstream/lib64/vulkan",
        ])
        .env("MACOSX_DEPLOYMENT_TARGET", "15.0")
        .status()
        .context("compiling avo-vmm from source")?;
    if !status.success() {
        bail!("compiling avo-vmm failed with {status}");
    }

    let helpers = app.join("Contents/Helpers");
    let resources = app.join("Contents/Resources");
    let bundled_graphics = helpers.join("gfxstream");
    let renderer = resources.join("gfxstream");
    copy(
        &avo_target.join("aarch64-apple-darwin/release/avo-vmm"),
        &helpers.join("avo-vmm"),
    )?;
    copy(&platform_tools.join("adb"), &helpers.join("adb"))?;
    for file in GRAPHICS_RESOURCES {
        copy(&graphics.join(file), &renderer.join(file))?;
    }
    // Helpers contains signed code; the ICD and metadata belong in Resources.
    for (file, up_to_contents) in GRAPHICS_LIBRARIES {
        copy(&graphics.join(file), &bundled_graphics.join(file))?;
        std::os::unix::fs::symlink(
            Path::new(up_to_contents)
                .join("Helpers/gfxstream")
                .join(file),
            renderer.join(file),
        )?;
    }
    let licenses = resources.join("licenses");
    copy(&avo.join("NOTICE"), &licenses.join("Avo-NOTICE"))?;
    copy(
        &platform_tools.join("NOTICE.txt"),
        &licenses.join("Android-platform-tools-NOTICE.txt"),
    )?;
    tool(
        "ditto",
        &[
            &path_str(&graphics.join("licenses"))?,
            &path_str(&licenses.join("gfxstream"))?,
        ],
    )?;
    let bluetooth = std::env::var_os("MIKO_BLUETOOTH_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| avo.join("build/bluetooth"));
    if bluetooth.join("rootcanal").is_file() {
        let bt_resources = resources.join("bluetooth");
        std::fs::create_dir_all(&bt_resources)?;
        copy(&bluetooth.join("rootcanal"), &helpers.join("rootcanal"))?;
        let link = bt_resources.join("rootcanal");
        let _ = std::fs::remove_file(&link);
        std::os::unix::fs::symlink(Path::new("../../Helpers/rootcanal"), &link)?;
        if bluetooth.join("source.properties").is_file() {
            copy(
                &bluetooth.join("source.properties"),
                &bt_resources.join("source.properties"),
            )?;
        }
        if bluetooth.join("licenses").is_dir() {
            tool(
                "ditto",
                &[
                    &path_str(&bluetooth.join("licenses"))?,
                    &path_str(&licenses.join("bluetooth"))?,
                ],
            )?;
        }
    }
    Ok(())
}

fn assemble_swiftui_app(
    root: &Path,
    bin: &Path,
    center: &Path,
    app: &Path,
    version: &str,
) -> Result<()> {
    let contents = app.join("Contents");
    copy(center, &contents.join("MacOS/Miko"))?;
    for helper in ["miko", "miko-center-bridge"] {
        copy(&bin.join(helper), &contents.join("Helpers").join(helper))?;
    }
    let resources = contents.join("Resources");
    tool(
        "bash",
        &[
            &path_str(&root.join("crates/miko-backend/guest/build-identity.sh"))?,
            &path_str(&resources.join("miko-identity-guest"))?,
        ],
    )?;
    copy(
        &root.join("apps/miko-swiftui/Resources/Miko.icns"),
        &resources.join("Miko.icns"),
    )?;
    for lproj in ["en", "zh-Hans"] {
        copy(
            &root.join(format!(
                "apps/miko-swiftui/Resources/{lproj}.lproj/Localizable.strings"
            )),
            &resources.join(format!("{lproj}.lproj/Localizable.strings")),
        )?;
        copy(
            &root.join(format!(
                "apps/miko-swiftui/Resources/{lproj}.lproj/InfoPlist.strings"
            )),
            &resources.join(format!("{lproj}.lproj/InfoPlist.strings")),
        )?;
    }
    for (from, name) in [
        ("LICENSE-APACHE", "LICENSE-APACHE"),
        ("apps/miko-swiftui/LICENSE-GPL", "LICENSE-GPL"),
        ("NOTICE", "NOTICE"),
    ] {
        copy(&root.join(from), &resources.join("licenses").join(name))?;
    }
    let template = std::fs::read_to_string(root.join("packaging/swiftui/Miko-Info.plist.in"))
        .context("reading packaging/swiftui/Miko-Info.plist.in")?;
    let plist = contents.join("Info.plist");
    std::fs::write(
        &plist,
        render_version(&template, version, "Miko-Info.plist.in")?,
    )?;
    std::fs::write(contents.join("PkgInfo"), "APPL????")?;
    tool("plutil", &["-lint", &path_str(&plist)?])
}

fn pack_mcpb(root: &Path, miko: &Path, dir: &Path, mcpb: &Path, version: &str) -> Result<()> {
    copy(miko, &dir.join("server/miko"))?;
    for (from, name) in [
        ("assets/brand/app-icon-512.png", "icon.png"),
        ("LICENSE-APACHE", "LICENSE-APACHE"),
        ("NOTICE", "NOTICE"),
    ] {
        copy(&root.join(from), &dir.join(name))?;
    }
    let template = std::fs::read_to_string(root.join("packaging/mcp/manifest.json"))
        .context("reading packaging/mcp/manifest.json")?;
    let manifest = render_version(&template, version, "manifest.json")?;
    serde_json::from_str::<serde_json::Value>(&manifest).context("manifest.json is not JSON")?;
    std::fs::write(dir.join("manifest.json"), manifest)?;
    tool_output("zip", &["-X", "-r", "-q", &path_str(mcpb)?, "."], dir)?;
    Ok(())
}

/// Fills `@VERSION@` in a packaging template.
fn render_version(template: &str, version: &str, file: &str) -> Result<String> {
    if !template.contains("@VERSION@") {
        bail!("{file} has no @VERSION@ placeholder");
    }
    if version.is_empty()
        || !version
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-')
    {
        bail!("invalid version `{version}`");
    }
    Ok(template.replace("@VERSION@", version))
}

/// How the release is signed.
#[derive(Debug, PartialEq)]
enum Signing {
    /// Hardened runtime with the Developer ID identity, then notarization.
    DeveloperId,
    /// Ad-hoc only, with the reason shown as a warning.
    AdHoc(&'static str),
}

fn signing_mode(identity: Option<&str>, dry_run: bool, rehearsal: bool) -> Signing {
    match (identity.filter(|s| !s.is_empty()), dry_run, rehearsal) {
        (_, _, true) => Signing::AdHoc(
            "rehearsal: the app is ad-hoc signed only; Developer ID signing and notarization are NOT verified",
        ),
        (_, true, _) => Signing::AdHoc("dry run: the app is ad-hoc signed only"),
        (Some(_), false, false) => Signing::DeveloperId,
        (None, false, false) => Signing::AdHoc(
            "Apple Developer ID secrets are missing; this release is unsigned (ad-hoc). Users open it from System Settings › Privacy & Security › Open Anyway (D32)",
        ),
    }
}

fn warn_ad_hoc(message: &str) {
    if std::env::var_os("GITHUB_ACTIONS").is_some() && !message.starts_with("dry run") {
        println!("::warning::{message}");
    } else {
        println!("xtask: warning: {message}");
    }
}

/// The release pipeline currently exercises ad-hoc app signing only.
fn sign_swiftui(root: &Path, app: &Path, signing: &Signing) -> Result<()> {
    match signing {
        Signing::DeveloperId => bail!(
            "Developer ID signing and notarization are not enabled in `cargo xtask release`; \
             use `--rehearsal` for a local ad-hoc build"
        ),
        Signing::AdHoc(message) => {
            warn_ad_hoc(message);
            let status = Command::new("bash")
                .arg(root.join("packaging/macos/sign.sh"))
                .arg("app")
                .arg(app)
                .env(SIGNING_IDENTITY_ENV, "-")
                .status()
                .context("running packaging/macos/sign.sh")?;
            if !status.success() {
                bail!("signing the app failed with {status}");
            }
            Ok(())
        }
    }
}

fn path_is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

fn require_file(path: &Path, what: &str) -> Result<()> {
    if !path.is_file() {
        bail!("missing {what}: {}", path.display());
    }
    Ok(())
}

fn check_macho_arm64(path: &Path) -> Result<()> {
    let out = Command::new("file")
        .arg(path)
        .output()
        .with_context(|| format!("running file on {}", path.display()))?;
    let text = String::from_utf8_lossy(&out.stdout);
    if !text.contains("arm64") {
        bail!(
            "{} is not an arm64 Mach-O ({})",
            path.display(),
            text.trim()
        );
    }
    Ok(())
}

fn plist_json(path: &Path) -> Result<Value> {
    let out = Command::new("plutil")
        .args(["-convert", "json", "-o", "-"])
        .arg(path)
        .output()
        .with_context(|| format!("running plutil on {}", path.display()))?;
    if !out.status.success() {
        bail!(
            "plutil cannot read {}: {}",
            path.display(),
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    serde_json::from_slice(&out.stdout)
        .with_context(|| format!("{} is not a JSON plist", path.display()))
}

struct Captured {
    success: bool,
    /// stdout and stderr, for error messages and human-readable verdicts.
    output: String,
    /// stdout only, for commands that print JSON.
    stdout: String,
}

fn capture_command(mut command: Command, label: &str) -> Result<Captured> {
    let out = command
        .output()
        .with_context(|| format!("running {label}"))?;
    let mut text = String::from_utf8_lossy(&out.stdout).trim_end().to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).trim_end().to_string();
    if !stderr.is_empty() {
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str(&stderr);
    }
    Ok(Captured {
        success: out.status.success(),
        output: text,
        stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
    })
}

fn capture(program: &str, args: &[&str]) -> Result<Captured> {
    let mut command = Command::new(program);
    command.args(args);
    capture_command(command, program)
}

fn capture_env(
    program: &str,
    args: &[&str],
    envs: &[(&str, &Path)],
    remove: &[&str],
) -> Result<Captured> {
    let mut command = Command::new(program);
    command.args(args);
    for (key, value) in envs {
        command.env(key, value);
    }
    for key in remove {
        command.env_remove(key);
    }
    capture_command(command, program)
}

fn modified(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path)
        .ok()
        .and_then(|meta| meta.modified().ok())
}

fn count_tree(root: &Path) -> Result<(usize, usize)> {
    let mut files = 0;
    let mut directories = 0;
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        directories += 1;
        for entry in
            std::fs::read_dir(&dir).with_context(|| format!("reading {}", dir.display()))?
        {
            let entry = entry?;
            let meta = std::fs::symlink_metadata(entry.path())?;
            if meta.is_dir() {
                stack.push(entry.path());
            } else if meta.is_file() {
                files += 1;
            }
        }
    }
    Ok((files, directories))
}

fn log_tail(path: &Path) -> String {
    match std::fs::read_to_string(path) {
        Ok(text) => {
            let lines: Vec<&str> = text.lines().rev().take(15).collect();
            lines.into_iter().rev().collect::<Vec<_>>().join("\n")
        }
        Err(_) => "<no log>".to_owned(),
    }
}

/// Evidence collected by the mounted-DMG checks; rendered into `report.md`
/// during a rehearsal.
#[derive(Debug, Default)]
struct Evidence {
    blocks: Vec<(&'static str, Vec<String>)>,
    unverified: Vec<String>,
}

impl Evidence {
    fn line(&mut self, section: &'static str, text: impl Into<String>) {
        match self.blocks.last_mut() {
            Some((title, lines)) if *title == section => lines.push(text.into()),
            _ => self.blocks.push((section, vec![text.into()])),
        }
    }

    fn unverified(&mut self, text: impl Into<String>) {
        self.unverified.push(text.into());
    }
}

fn verify_swiftui_dmg(
    dmg: &Path,
    mountpoint: &Path,
    version: &str,
    scan: bool,
    rehearsal: bool,
    allow_bundled_image: bool,
) -> Result<Evidence> {
    std::fs::create_dir_all(mountpoint)?;
    let mut evidence = Evidence::default();
    let integrity = capture("hdiutil", &["verify", &path_str(dmg)?])?;
    if !integrity.success {
        bail!(
            "`hdiutil verify` failed for {}: {}",
            dmg.display(),
            integrity.output
        );
    }
    evidence.line(
        "DMG image",
        "- PASS `hdiutil verify` reports a valid checksum for the compressed image",
    );
    attach_dmg(dmg, mountpoint, tool)?;
    let result = (|| -> Result<()> {
        let app = mountpoint.join("miko simulator.app");
        let applications = mountpoint.join("Applications");
        if std::fs::read_link(&applications).ok().as_deref() != Some(Path::new("/Applications")) {
            bail!("the mounted DMG has no /Applications symlink for drag-and-drop install");
        }
        evidence.line(
            "Bundle structure (mounted DMG)",
            "- PASS the DMG volume has the `miko simulator.app` bundle and an `/Applications` symlink",
        );
        check_swiftui_bundle(&app, version, &mut evidence)?;
        check_swiftui_signature(&app, &mut evidence)?;
        check_cli_from_dmg(&app, version, &mut evidence)?;
        if allow_bundled_image {
            let bundled_dir = app.join("Contents/Resources/bundled-image");
            let zip = bundled_dir.join("image.zip");
            let manifest = bundled_dir.join("manifest.json");
            require_file(&zip, "bundled Android 15 image archive")?;
            require_file(&manifest, "bundled Android 15 image manifest")?;
            verify_zip_contains_cuttlefish_images(&zip)?;
            let (_, image_version, api) = read_image_metadata(&bundled_dir)?;
            if api != IMAGE_API_LEVEL {
                bail!("expected bundled image API {IMAGE_API_LEVEL}, found {api}");
            }
            evidence.line(
                "Bundled image",
                format!(
                    "- PASS verified bundled Android {image_version} (API {api}) archive `{}`",
                    zip.display()
                ),
            );
        }
        if scan {
            let found = scan_tree_with_options(mountpoint, allow_bundled_image)?;
            if !found.is_empty() {
                for finding in &found {
                    eprintln!(
                        "xtask: scan: {}: {}",
                        finding.path.display(),
                        finding.reason
                    );
                }
                bail!("{} forbidden file(s) in the mounted DMG", found.len());
            }
            let (files, directories) = count_tree(mountpoint)?;
            evidence.line(
                "Forbidden-content scan",
                format!(
                    "- PASS {files} files / {directories} directories: {} The rules are the same `classify_name`/\
                     `classify_content` set that `cargo xtask release --scan` uses.",
                    if allow_bundled_image {
                        "only the expected bundled Android 15 image archive and no unexpected system image or APK."
                    } else {
                        "no forbidden system image or unapproved APK."
                    }
                ),
            );
        } else {
            evidence.line(
                "Forbidden-content scan",
                "- SKIPPED (--scan was not requested)",
            );
        }
        if rehearsal {
            rehearse_install(&app, version, allow_bundled_image, &mut evidence)?;
            add_unverified(&mut evidence);
        }
        Ok(())
    })();
    let detached = tool("hdiutil", &["detach", &path_str(mountpoint)?]);
    std::fs::remove_dir(mountpoint).ok();
    result?;
    detached?;
    Ok(evidence)
}

fn check_swiftui_bundle(app: &Path, version: &str, evidence: &mut Evidence) -> Result<()> {
    let contents = app.join("Contents");
    for (relative, what) in [
        ("MacOS/Miko", "SwiftUI device center"),
        ("Helpers/miko", "CLI, daemon and MCP server"),
        ("Helpers/miko-center-bridge", "center bridge"),
        ("Helpers/avo-vmm", "Avo VM engine"),
        ("Helpers/adb", "Android Debug Bridge"),
    ] {
        let path = contents.join(relative);
        if !path_is_executable(&path) {
            bail!("missing or not executable in the app bundle: {relative} ({what})");
        }
        check_macho_arm64(&path)?;
        evidence.line(
            "Bundle structure (mounted DMG)",
            format!("- PASS `Contents/{relative}` present, executable, arm64 ({what})"),
        );
    }
    for file in GRAPHICS_LIBRARIES
        .iter()
        .map(|(file, _)| file)
        .chain(GRAPHICS_RESOURCES)
    {
        require_file(
            &contents.join("Resources/gfxstream").join(file),
            "bundled graphics input",
        )?;
    }
    for (relative, why) in [
        (
            "Helpers/MikoSwiftUIPrototype.app",
            "ADR-0003: the production bundle must not ship the standalone player app",
        ),
        (
            "Resources/test-package",
            "the production bundle must not carry the M1 test-package sentinel",
        ),
    ] {
        if contents.join(relative).exists() {
            bail!("unexpected {relative} in the production bundle: {why}");
        }
    }
    evidence.line(
        "Bundle structure (mounted DMG)",
        "- PASS no `Helpers/MikoSwiftUIPrototype.app` (ADR-0003) and no M1 test-package sentinel",
    );
    let pkginfo = std::fs::read_to_string(contents.join("PkgInfo")).context("reading PkgInfo")?;
    if pkginfo.trim() != "APPL????" {
        bail!("unexpected PkgInfo content: {:?}", pkginfo.trim());
    }
    let resources = contents.join("Resources");
    for relative in [
        "Resources/sdk",
        "Resources/runtime",
        "Resources/helper",
        "Helpers/miko-swiftui-bridge",
    ] {
        if contents.join(relative).exists() {
            bail!("unexpected retired runtime component in the bundle: {relative}");
        }
    }
    let icon = resources.join("Miko.icns");
    require_file(&icon, "the app icon")?;
    let icon_bytes = std::fs::read(&icon)?;
    if !icon_bytes.starts_with(b"icns") {
        bail!("Miko.icns has no `icns` magic");
    }
    evidence.line(
        "Bundle structure (mounted DMG)",
        "- PASS `Resources/Miko.icns` (icns magic)",
    );
    for (lproj, language) in [("en", "English"), ("zh-Hans", "Simplified Chinese")] {
        let table = resources.join(format!("{lproj}.lproj/Localizable.strings"));
        require_file(&table, "a localisation table")?;
        let text = std::fs::read_to_string(&table)
            .with_context(|| format!("reading {}", table.display()))?;
        if !text.contains('=') {
            bail!("{} has no key/value entries", table.display());
        }
        evidence.line(
            "Bundle structure (mounted DMG)",
            format!(
                "- PASS `Resources/{lproj}.lproj/Localizable.strings` ({language}, {} lines)",
                text.lines().count()
            ),
        );
    }
    let licences = resources.join("licenses");
    for name in ["LICENSE-APACHE", "LICENSE-GPL", "NOTICE"] {
        require_file(&licences.join(name), "a licence file")?;
    }
    let apache = std::fs::read_to_string(licences.join("LICENSE-APACHE"))?;
    if !apache.contains("Apache License") {
        bail!("Resources/licenses/LICENSE-APACHE does not look like the Apache licence");
    }
    let gpl = std::fs::read_to_string(licences.join("LICENSE-GPL"))?;
    if !gpl.contains("GNU GENERAL PUBLIC LICENSE") {
        bail!("Resources/licenses/LICENSE-GPL does not look like the GNU GPL");
    }
    evidence.line(
        "Bundle structure (mounted DMG)",
        "- PASS `Resources/licenses/` has LICENSE-APACHE, LICENSE-GPL and NOTICE",
    );

    let plist_path = contents.join("Info.plist");
    let plist = plist_json(&plist_path)?;
    let text_field = |key: &str| plist.get(key).and_then(Value::as_str).map(str::to_owned);
    let expected = [
        ("CFBundleIdentifier", "ly.miko.Miko"),
        ("CFBundleExecutable", "Miko"),
        ("CFBundleIconFile", "Miko"),
        ("CFBundleShortVersionString", version),
        ("CFBundleVersion", version),
        ("LSMinimumSystemVersion", "15.0"),
    ];
    for (key, want) in expected {
        let got = text_field(key);
        if got.as_deref() != Some(want) {
            bail!("Info.plist {key} is {got:?}, expected {want:?}");
        }
    }
    if plist
        .get("NSHighResolutionCapable")
        .and_then(Value::as_bool)
        != Some(true)
    {
        bail!("Info.plist NSHighResolutionCapable is not true");
    }
    let localizations: Vec<&str> = plist
        .get("CFBundleLocalizations")
        .and_then(Value::as_array)
        .map(|items| items.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    for language in ["en", "zh-Hans"] {
        if !localizations.contains(&language) {
            bail!("Info.plist CFBundleLocalizations is missing {language}");
        }
    }
    evidence.line(
        "Bundle structure (mounted DMG)",
        format!(
            "- PASS `Info.plist`: `ly.miko.Miko` {version}, LSMinimumSystemVersion 15.0, \
             NSHighResolutionCapable, CFBundleIconFile=Miko, \
             en + zh-Hans localisations"
        ),
    );
    Ok(())
}

fn check_swiftui_signature(app: &Path, evidence: &mut Evidence) -> Result<()> {
    let verify = capture(
        "codesign",
        &["--verify", "--strict", "--verbose=2", &path_str(app)?],
    )?;
    if !verify.success {
        bail!(
            "`codesign --verify --strict` failed on the mounted miko simulator.app:\n{}",
            verify.output
        );
    }
    let mut binaries = vec![
        "Helpers/miko",
        "Helpers/miko-center-bridge",
        "Helpers/adb",
        "MacOS/Miko",
        "Helpers/gfxstream/lib64/libgfxstream_backend.dylib",
        "Helpers/gfxstream/lib64/vulkan/libvulkan.dylib",
        "Helpers/gfxstream/lib64/vulkan/libMoltenVK.dylib",
    ];
    if app.join("Contents/Helpers/rootcanal").exists() {
        binaries.push("Helpers/rootcanal");
    }
    for relative in binaries {
        let path = app.join("Contents").join(relative);
        let check = capture("codesign", &["--verify", "--strict", &path_str(&path)?])?;
        if !check.success {
            bail!(
                "nested signature does not verify: {relative}\n{}",
                check.output
            );
        }
    }
    let vmm = app.join("Contents/Helpers/avo-vmm");
    tool(
        "codesign",
        &[
            "--verify",
            "--strict",
            "-R=entitlement[\"com.apple.security.hypervisor\"] exists",
            &path_str(&vmm)?,
        ],
    )?;
    let display = capture("codesign", &["-dv", &path_str(app)?])?;
    if !display.output.contains("Signature=adhoc") || !display.output.contains("runtime") {
        bail!(
            "expected an ad-hoc hardened-runtime signature on the mounted app:\n{}",
            display.output
        );
    }
    evidence.line(
        "Signature (inside-out)",
        "- PASS gfxstream, Vulkan and MoltenVK libraries, then `avo-vmm` with \
         `com.apple.security.hypervisor`, then the remaining helpers and the app. \
         Every embedded signature verifies.",
    );
    evidence.line(
        "Signature (inside-out)",
        "- PASS `codesign --verify --strict`: valid on disk, satisfies its Designated Requirement; \
         every nested executable verifies too",
    );
    evidence.line(
        "Signature (inside-out)",
        "- PASS `codesign -dv` reports an ad-hoc hardened-runtime signature \
         (`--options runtime --timestamp=none --sign -`)",
    );
    Ok(())
}

fn check_cli_from_dmg(app: &Path, version: &str, evidence: &mut Evidence) -> Result<()> {
    let cli = app.join("Contents/Helpers/miko");
    let mut command = Command::new(&cli);
    command
        .arg("--version")
        .env_remove("MIKO_HOME")
        .env_remove("MIKO_DAEMON_BIN");
    let captured = capture_command(command, "miko --version from the DMG")?;
    let expected = format!("miko {version}");
    if !captured.success || captured.output.trim() != expected {
        bail!(
            "the bundled CLI does not run from the mounted DMG (expected {expected:?}): {}",
            captured.output
        );
    }
    evidence.line(
        "CLI from the DMG",
        format!(
            "- PASS `Contents/Helpers/miko --version` → `{expected}` (read-only mounted image)"
        ),
    );
    Ok(())
}

/// Installs the mounted app into a temporary directory, launches it with an
/// isolated `MIKO_HOME`, checks the daemon auto-start and `daemon status`,
/// verifies the real user home and `/Applications` were untouched, then runs
/// `miko uninstall --purge` in the isolated environment. Everything is
/// best-effort cleaned up; the checks themselves are hard requirements.
fn rehearse_install(
    mounted_app: &Path,
    version: &str,
    allow_bundled_image: bool,
    evidence: &mut Evidence,
) -> Result<()> {
    // `/tmp` (not `temp_dir()`, which is `/var/folders/...` on macOS): the
    // daemon Unix socket path must stay below SUN_LEN, and the isolated home
    // lives under this directory.
    let root = PathBuf::from("/tmp").join(format!("miko-release-rehearsal-{}", std::process::id()));
    let result = rehearse_install_inner(mounted_app, version, allow_bundled_image, evidence, &root);
    kill_leftovers(&root).ok();
    let _ = std::fs::remove_dir_all(&root);
    result
}

fn rehearse_install_inner(
    mounted_app: &Path,
    version: &str,
    allow_bundled_image: bool,
    evidence: &mut Evidence,
    root: &Path,
) -> Result<()> {
    std::fs::create_dir_all(root.join("user-home"))?;
    let install_app = root.join("install/miko simulator.app");
    tool(
        "ditto",
        &[&path_str(mounted_app)?, &path_str(&install_app)?],
    )?;
    let verify = capture(
        "codesign",
        &["--verify", "--strict", &path_str(&install_app)?],
    )?;
    if !verify.success {
        bail!("the ad-hoc signature does not verify after copying the app out of the DMG");
    }
    evidence.line(
        "Isolated install (rehearsal)",
        format!(
            "- PASS copied the mounted app to `{}` (an install directory independent of \
             /Applications) and the signature still verifies",
            install_app.display()
        ),
    );

    // Gatekeeper is expected to reject an ad-hoc, unnotarized build; report the
    // observed verdict instead of claiming it passed.
    let gate = capture(
        "spctl",
        &[
            "--assess",
            "--type",
            "execute",
            "--verbose=4",
            &path_str(&install_app)?,
        ],
    )?;
    let first_line = gate.output.lines().next().unwrap_or("").trim().to_owned();
    if gate.success {
        evidence.line(
            "Gatekeeper",
            format!("- ACCEPTED by `spctl --assess`: {first_line}"),
        );
    } else {
        evidence.line(
            "Gatekeeper",
            format!(
                "- EXPECTED REJECTION (`spctl --assess`, ad-hoc and not notarized): `{first_line}`"
            ),
        );
    }

    let home = root.join("miko-home");
    let fake_home = root.join("user-home");
    std::fs::create_dir_all(&home)?;
    let real_home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute());
    let real_data = real_home
        .as_ref()
        .map(|path| path.join("Library/Application Support/miko"));
    let real_mcp: Vec<(String, Option<SystemTime>)> = real_home
        .as_ref()
        .map(|path| {
            [".claude.json", ".cursor/mcp.json"]
                .into_iter()
                .map(|name| (name.to_owned(), modified(&path.join(name))))
                .collect()
        })
        .unwrap_or_default();
    let before_data = real_data.as_deref().and_then(modified);
    let before_app = modified(Path::new("/Applications/miko simulator.app"));

    let log_path = root.join("center.log");
    let log = std::fs::File::create(&log_path)?;
    let log_err = log.try_clone()?;
    let mut launched = LaunchedApp::spawn(&install_app, &home, &fake_home, log, log_err)?;
    let socket = home.join("data/daemon.sock");
    let started = Instant::now();
    let mut ready = false;
    for _ in 0..240 {
        // A Unix domain socket is not a regular file, so `is_file()` would
        // never become true here.
        if socket.exists() {
            ready = true;
            break;
        }
        if launched.exited()? {
            bail!(
                "the packaged center exited during startup; {}\nlog:\n{}",
                version,
                log_tail(&log_path)
            );
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    if !ready {
        bail!(
            "the isolated daemon socket {} did not appear; log:\n{}",
            socket.display(),
            log_tail(&log_path)
        );
    }
    evidence.line(
        "Isolated launch (rehearsal)",
        format!(
            "- PASS launched `Contents/MacOS/Miko` with `MIKO_HOME={}` and no `MIKO_DAEMON_BIN`; \
             the daemon socket appeared after {:.1}s",
            home.display(),
            started.elapsed().as_secs_f64()
        ),
    );

    let ps = capture("ps", &["-ww", "-axo", "pid=,command="])?;
    let helpers = install_app.join("Contents/Helpers");
    let bridge_marker = format!("{}/miko-center-bridge", helpers.display());
    let daemon_marker = format!("{}/miko daemon", helpers.display());
    if !ps.output.lines().any(|line| line.contains(&bridge_marker)) {
        bail!(
            "the center bridge is not running from Contents/Helpers; log:\n{}",
            log_tail(&log_path)
        );
    }
    if !ps.output.lines().any(|line| line.contains(&daemon_marker)) {
        bail!("the daemon was not auto-started from Contents/Helpers/miko");
    }
    evidence.line(
        "Isolated launch (rehearsal)",
        "- PASS both the center bridge and the daemon run from `Contents/Helpers` \
         (bundle-relative discovery, no development paths or `MIKO_DAEMON_BIN`)",
    );

    let cli = install_app.join("Contents/Helpers/miko");
    let status = capture_env(
        &path_str(&cli)?,
        &["--json", "daemon", "status"],
        &[("MIKO_HOME", &home)],
        &["MIKO_DAEMON_BIN"],
    )?;
    if !status.success {
        bail!("`miko --json daemon status` failed: {}", status.output);
    }
    let status_json: Value =
        serde_json::from_str(&status.stdout).context("daemon status is not JSON")?;
    if !has_supported_cli_envelope(&status_json) {
        bail!(
            "daemon status has an unexpected JSON envelope: {}",
            status.output
        );
    }
    if status_json.get("ok").and_then(Value::as_bool) != Some(true) {
        bail!("daemon status is not ok: {}", status.output);
    }
    let result = status_json.get("result").cloned().unwrap_or(Value::Null);
    let reported_socket = result
        .get("socket")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let reported_version = result
        .get("version")
        .and_then(Value::as_str)
        .unwrap_or_default();
    if !reported_socket.contains(&home.display().to_string()) {
        bail!(
            "the daemon reports socket {reported_socket:?}, which is not under the isolated home"
        );
    }
    evidence.line(
        "Isolated launch (rehearsal)",
        format!(
            "- PASS bundled `miko --json daemon status` → ok, version {reported_version}, \
             socket `{reported_socket}`"
        ),
    );

    let listed = capture_env(
        &path_str(&cli)?,
        &["--json", "device", "list"],
        &[("MIKO_HOME", &home)],
        &["MIKO_DAEMON_BIN"],
    )?;
    let value: Value = serde_json::from_str(&listed.stdout).context("device list is not JSON")?;
    if !listed.success || value.get("result") != Some(&Value::Array(vec![])) {
        bail!(
            "the isolated device registry is not empty: {}",
            listed.output
        );
    }
    evidence.line(
        "Isolated launch (rehearsal)",
        "- PASS the bundled CLI and daemon opened an empty Avo device registry",
    );

    if allow_bundled_image {
        let images = capture_env(
            &path_str(&cli)?,
            &["--json", "call", "image.list"],
            &[("MIKO_HOME", &home)],
            &["MIKO_DAEMON_BIN"],
        )?;
        let img_json: Value =
            serde_json::from_str(&images.stdout).context("image.list is not JSON")?;
        let has_api35 = img_json
            .get("result")
            .and_then(Value::as_array)
            .is_some_and(|rows| {
                rows.iter()
                    .any(|row| row.get("api").and_then(Value::as_u64) == Some(IMAGE_API_LEVEL))
            });
        if !images.success || !has_api35 {
            bail!(
                "bundled Android 15 image did not unpack cleanly during isolated launch: {}",
                images.output
            );
        }
        evidence.line(
            "Bundled image (rehearsal)",
            "- PASS offline `miko --json call image.list` auto-unpacked Android 15 (API 35) into the isolated home",
        );
    }

    launched.stop();
    drop(launched);
    kill_leftovers(root)?;

    let after_data = real_data.as_deref().and_then(modified);
    if before_data != after_data {
        bail!("the real ~/Library/Application Support/miko changed during the rehearsal");
    }
    evidence.line(
        "Isolation",
        if before_data.is_some() {
            "- PASS real `~/Library/Application Support/miko` untouched (mtime unchanged)"
        } else {
            "- PASS no real `~/Library/Application Support/miko` was created or touched"
        },
    );
    if before_app != modified(Path::new("/Applications/miko simulator.app")) {
        bail!("/Applications/miko simulator.app changed during the rehearsal");
    }
    evidence.line(
        "Isolation",
        if before_app.is_some() {
            "- PASS `/Applications/miko simulator.app` untouched (mtime unchanged)"
        } else {
            "- PASS no `/Applications/miko simulator.app` was installed or touched"
        },
    );
    let mcp_changed: Vec<&str> = real_mcp
        .iter()
        .filter(|(name, before)| {
            modified(&real_home.as_ref().map(|h| h.join(name)).unwrap_or_default()) != *before
        })
        .map(|(name, _)| name.as_str())
        .collect();
    if !mcp_changed.is_empty() {
        bail!("real MCP client config(s) changed during the rehearsal: {mcp_changed:?}");
    }
    evidence.line(
        "Isolation",
        "- PASS real `~/.claude.json` and `~/.cursor/mcp.json` untouched (the uninstall rehearsal \
         uses its own HOME)",
    );

    uninstall_rehearsal(&cli, &home, &fake_home, evidence)?;
    Ok(())
}

fn uninstall_rehearsal(
    cli: &Path,
    home: &Path,
    fake_home: &Path,
    evidence: &mut Evidence,
) -> Result<()> {
    // Seed an MCP client config in the isolated HOME: the rehearsal should
    // remove Miko's entry, keep unrelated ones and write a backup. The real
    // MCP configs are never opened because HOME is isolated.
    let fake_config = fake_home.join(".cursor/mcp.json");
    if let Some(parent) = fake_config.parent() {
        std::fs::create_dir_all(parent)?;
    }
    std::fs::write(
        &fake_config,
        r#"{"mcpServers":{"miko":{"command":"miko","args":["mcp"]},"keep":{"command":"other"}}}"#,
    )?;
    let captured = capture_env(
        &path_str(cli)?,
        &["--json", "uninstall", "--purge", "--yes"],
        &[("MIKO_HOME", home), ("HOME", fake_home)],
        &["MIKO_DAEMON_BIN"],
    )?;
    if !captured.success {
        bail!("`miko uninstall --purge --yes` failed: {}", captured.output);
    }
    let json: Value = serde_json::from_str(&captured.stdout)
        .context("uninstall output is not JSON; expected --json")?;
    if json.get("ok").and_then(Value::as_bool) != Some(true) {
        bail!("uninstall did not report ok: {}", captured.output);
    }
    let report = json.get("result").cloned().unwrap_or(Value::Null);
    if report.get("purged").and_then(Value::as_bool) != Some(true) {
        bail!("uninstall did not report purged=true: {}", captured.output);
    }
    for part in ["data", "cache", "logs"] {
        let path = home.join(part);
        if path.exists() {
            bail!("uninstall --purge left {} behind", path.display());
        }
    }
    let cleaned: Value = serde_json::from_str(
        &std::fs::read_to_string(&fake_config)
            .with_context(|| format!("reading {}", fake_config.display()))?,
    )
    .with_context(|| format!("{} is not JSON after uninstall", fake_config.display()))?;
    if cleaned
        .get("mcpServers")
        .and_then(|servers| servers.get("miko"))
        .is_some()
    {
        bail!("uninstall --purge did not remove Miko's MCP entry from the isolated HOME");
    }
    if cleaned
        .get("mcpServers")
        .and_then(|servers| servers.get("keep"))
        .is_none()
    {
        bail!("uninstall --purge removed an unrelated MCP entry");
    }
    if !fake_home.join(".cursor/mcp.json.miko-backup").is_file() {
        bail!("uninstall --purge did not back up the MCP config it changed");
    }
    evidence.line(
        "Uninstall (rehearsal)",
        format!(
            "- PASS `miko --json uninstall --purge --yes` on the isolated HOME: ok, purged=true; \
             removed `{}/data`, `cache` and `logs`",
            home.display()
        ),
    );
    evidence.line(
        "Uninstall (rehearsal)",
        "- PASS removed only Miko's seeded MCP entry from the isolated `~/.cursor/mcp.json`, kept \
         the unrelated entry and wrote the `.miko-backup` file",
    );
    Ok(())
}

fn add_unverified(evidence: &mut Evidence) {
    evidence.unverified(
        "- Developer ID signing, notarization and stapling. The rehearsal uses an ad-hoc signature.",
    );
    evidence.unverified(
        "- Upgrade and downgrade. The rehearsal installs one build into an empty data directory.",
    );
    evidence.unverified(
        "- Android VM startup and input. Run the Avo end-to-end check with a local Cuttlefish image.",
    );
}

struct LaunchedApp {
    child: std::process::Child,
    cli: PathBuf,
    home: PathBuf,
    stopped: bool,
}

impl LaunchedApp {
    fn spawn(
        app: &Path,
        home: &Path,
        fake_home: &Path,
        stdout: std::fs::File,
        stderr: std::fs::File,
    ) -> Result<Self> {
        let executable = app.join("Contents/MacOS/Miko");
        let child = Command::new(&executable)
            .env("MIKO_HOME", home)
            .env("HOME", fake_home)
            .env_remove("MIKO_DAEMON_BIN")
            .stdout(Stdio::from(stdout))
            .stderr(Stdio::from(stderr))
            .spawn()
            .with_context(|| format!("launching {}", executable.display()))?;
        Ok(Self {
            child,
            cli: app.join("Contents/Helpers/miko"),
            home: home.to_path_buf(),
            stopped: false,
        })
    }

    fn exited(&mut self) -> Result<bool> {
        Ok(self
            .child
            .try_wait()
            .context("checking the launched center")?
            .is_some())
    }

    fn stop(&mut self) {
        if self.stopped {
            return;
        }
        self.stopped = true;
        // The daemon is detached from the app, so stop it for this isolated
        // home first; a failure here is only best-effort cleanup.
        let _ = Command::new(&self.cli)
            .args(["--json", "daemon", "stop"])
            .env("MIKO_HOME", &self.home)
            .output();
        let pid = self.child.id().to_string();
        let _ = Command::new("kill").args(["-TERM", &pid]).status();
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match self.child.try_wait() {
                Ok(Some(_)) => break,
                Ok(None) if Instant::now() >= deadline => {
                    let _ = self.child.kill();
                    let _ = self.child.wait();
                    break;
                }
                Ok(None) => std::thread::sleep(Duration::from_millis(100)),
                Err(_) => break,
            }
        }
    }
}

impl Drop for LaunchedApp {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Kills any process whose command line still mentions the rehearsal directory
/// (the app, its bridge and the isolated daemon). Only used on the temporary
/// install directory this run created.
fn kill_leftovers(root: &Path) -> Result<()> {
    let needle = root.display().to_string();
    if needle.is_empty() {
        return Ok(());
    }
    let ps = capture("ps", &["-axo", "pid=,command="])?;
    let mut pids: Vec<String> = Vec::new();
    for line in ps.output.lines() {
        if !line.contains(&needle) {
            continue;
        }
        if let Some(pid) = line.split_whitespace().next()
            && pid.chars().all(|c| c.is_ascii_digit())
        {
            pids.push(pid.to_owned());
        }
    }
    for pid in &pids {
        let _ = capture("kill", &["-TERM", pid]);
    }
    if !pids.is_empty() {
        std::thread::sleep(Duration::from_millis(500));
    }
    for pid in &pids {
        let _ = capture("kill", &["-KILL", pid]);
    }
    Ok(())
}

#[derive(Debug)]
struct Artifact {
    name: String,
    bytes: u64,
    sha256: String,
}

fn artifacts_from_sums(out: &Path, sums: &str) -> Result<Vec<Artifact>> {
    let mut artifacts = Vec::new();
    for line in sums.lines().filter(|line| !line.trim().is_empty()) {
        let (sha, name) = line
            .split_once("  ")
            .with_context(|| format!("unexpected shasum line: {line}"))?;
        let path = out.join(name.trim());
        let bytes = std::fs::metadata(&path)
            .with_context(|| format!("reading {}", path.display()))?
            .len();
        artifacts.push(Artifact {
            name: name.trim().to_owned(),
            bytes,
            sha256: sha.to_owned(),
        });
    }
    Ok(artifacts)
}

fn write_rehearsal_report(
    out: &Path,
    version: &str,
    artifacts: &[Artifact],
    evidence: &Evidence,
) -> Result<()> {
    let mut md = String::new();
    md.push_str("# Miko Avo release rehearsal\n\n");
    md.push_str(
        "Local rehearsal of the SwiftUI production release chain. It builds, assembles, signs \
         (ad-hoc, because no Developer ID credentials are present), packs, mounts and checks the \
         same `miko simulator.app` + DMG that `cargo xtask release` would produce, then \
         installs, launches and uninstalls it with an isolated `MIKO_HOME`. It writes only under \
         the output directory and `/tmp`, and never touches `/Applications` or the user's real \
         Miko data.\n\n",
    );
    md.push_str("- Command: `cargo xtask release --rehearsal`\n");
    md.push_str(&format!(
        "- Version: `{version}` (workspace Cargo version, rendered into `Info.plist` and checked \
         from the mounted DMG)\n"
    ));
    md.push_str(
        "- GUI: SwiftUI device center (`Contents/MacOS/Miko`); the production bundle contains no \
         standalone player app (ADR-0003)\n",
    );
    md.push_str(&format!("- Output directory: `{}`\n\n", out.display()));
    md.push_str("## Artifacts\n\n| artifact | bytes | sha256 |\n|---|---:|---|\n");
    for artifact in artifacts {
        md.push_str(&format!(
            "| `{}` | {} | `{}` |\n",
            artifact.name, artifact.bytes, artifact.sha256
        ));
    }
    md.push('\n');
    for (title, lines) in &evidence.blocks {
        md.push_str(&format!("## {title}\n\n"));
        for line in lines {
            md.push_str(line);
            md.push('\n');
        }
        md.push('\n');
    }
    md.push_str("## Not verified in this rehearsal\n\n");
    for line in &evidence.unverified {
        md.push_str(line);
        md.push('\n');
    }
    md.push('\n');
    md.push_str("## Re-run\n\n```bash\ncargo xtask release --rehearsal\n```\n\n");
    md.push_str(
        "The rehearsal requires Apple Silicon, macOS 15 or later, Xcode and the workspace Rust toolchain. \
         Running Android devices also requires a local Avo.app, platform-tools and a Cuttlefish arm64 image.\n",
    );
    std::fs::write(out.join("report.md"), md)
        .with_context(|| format!("writing {}", out.join("report.md").display()))?;
    Ok(())
}

// Newer macOS releases can reject the deprecated hdiutil attach while
// accepting the same read-only request through diskutil image.
fn attach_dmg(
    dmg: &Path,
    mountpoint: &Path,
    mut run: impl FnMut(&str, &[&str]) -> Result<()>,
) -> Result<()> {
    let mountpoint = path_str(mountpoint)?;
    let dmg = path_str(dmg)?;
    match run(
        "hdiutil",
        &[
            "attach",
            "-readonly",
            "-nobrowse",
            "-noautoopen",
            "-mountpoint",
            &mountpoint,
            &dmg,
        ],
    ) {
        Ok(()) => Ok(()),
        Err(first) => run(
            "diskutil",
            &[
                "image",
                "attach",
                "--readOnly",
                "--mountOptions",
                "nobrowse",
                "--mountPoint",
                &mountpoint,
                &dmg,
            ],
        )
        .with_context(|| format!("hdiutil attach also failed: {first}")),
    }
}

#[derive(Debug, PartialEq)]
struct Finding {
    path: PathBuf,
    reason: &'static str,
}

/// Walks `root` without following symlinks and classifies every file.
fn scan_tree(root: &Path) -> Result<Vec<Finding>> {
    scan_tree_with_options(root, false)
}

fn scan_tree_with_options(root: &Path, allow_bundled_image: bool) -> Result<Vec<Finding>> {
    let mut findings = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in
            std::fs::read_dir(&dir).with_context(|| format!("reading {}", dir.display()))?
        {
            let entry = entry?;
            let path = entry.path();
            let kind = entry.file_type()?;
            let name = entry.file_name().to_string_lossy().to_lowercase();
            let is_bundled_image_entry = allow_bundled_image
                && ((kind.is_dir() && path.ends_with(BUNDLED_IMAGE_RESOURCE_DIR))
                    || (kind.is_file()
                        && (path.ends_with(format!("{BUNDLED_IMAGE_RESOURCE_DIR}/image.zip"))
                            || path.ends_with(format!(
                                "{BUNDLED_IMAGE_RESOURCE_DIR}/manifest.json"
                            ))
                            || path
                                .ends_with(format!("{BUNDLED_IMAGE_RESOURCE_DIR}/build.prop")))));
            if !allow_bundled_image && path.ends_with(BUNDLED_IMAGE_RESOURCE_DIR) {
                findings.push(Finding {
                    path: path.clone(),
                    reason: "bundled Android system image is not allowed in the standard edition",
                });
            }
            if is_bundled_image_entry {
                if kind.is_dir() {
                    stack.push(path);
                }
                continue;
            }
            let is_bundled_runtime_file = path.ends_with("miko simulator.app/Contents/Helpers/adb")
                || path
                    .ends_with("miko simulator.app/Contents/Resources/gfxstream/source.properties")
                || path
                    .ends_with("miko simulator.app/Contents/Resources/bluetooth/source.properties");
            let reason = if is_bundled_runtime_file && kind.is_file() {
                None
            } else {
                classify_name(&name)
            };
            if kind.is_dir() {
                if let Some(reason) = reason {
                    findings.push(Finding {
                        path: path.clone(),
                        reason,
                    });
                }
                stack.push(path);
            } else if kind.is_file()
                && let Some(reason) = reason.or_else(|| {
                    read_head(&path).ok().and_then(|head| {
                        if path
                            .ends_with("miko simulator.app/Contents/Resources/miko-identity-guest")
                            && head.starts_with(b"\x7fELF")
                        {
                            None
                        } else {
                            classify_content(&head)
                        }
                    })
                })
            {
                findings.push(Finding { path, reason });
            }
        }
    }
    findings.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(findings)
}

/// Enough of a file to see its magic numbers and an APK's first entries.
fn read_head(path: &Path) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let mut head = Vec::new();
    std::fs::File::open(path)?
        .take(64 * 1024)
        .read_to_end(&mut head)?;
    Ok(head)
}

/// Forbidden by file name (lowercased).
fn classify_name(name: &str) -> Option<&'static str> {
    const SDK_TOOLS: &[&str] = &[
        "emulator",
        "emulator-check",
        "adb",
        "fastboot",
        "sdkmanager",
        "avdmanager",
        "aapt",
        "aapt2",
        "mksdcard",
    ];
    const IMAGE_WORDS: &[&str] = &[
        "system",
        "vendor",
        "ramdisk",
        "userdata",
        "boot",
        "cache",
        "encryptionkey",
        "product",
    ];
    if name.contains("magisk") {
        return Some("unapproved Magisk payload");
    }
    if SDK_TOOLS.contains(&name) || name.starts_with("qemu-system") || name.starts_with("libqemu") {
        return Some(
            "Android SDK / emulator binary (downloaded on the user's machine, never bundled)",
        );
    }
    if name.starts_with("kernel-ranchu") || name == "kernel-qemu" {
        return Some("emulator kernel (system image component)");
    }
    if name.ends_with(".img") && IMAGE_WORDS.iter().any(|w| name.contains(w)) {
        return Some("Android system image");
    }
    if name == "source.properties" || name == "package.xml" {
        return Some("Android SDK package metadata");
    }
    None
}

/// Forbidden Android payload formats; the bundled identity guest is handled
/// separately by `scan_tree`.
fn classify_content(head: &[u8]) -> Option<&'static str> {
    let starts = |magic: &[u8]| head.starts_with(magic);
    if starts(b"\x7fELF") {
        return Some("ELF binary (Android/Linux code has no place in the macOS app)");
    }
    if starts(b"ANDROID!") || starts(b"VNDRBOOT") {
        return Some("Android boot image");
    }
    if starts(&[0x3a, 0xff, 0x26, 0xed]) {
        return Some("Android sparse image");
    }
    if head.get(1080..1082) == Some(&[0x53, 0xef]) {
        return Some("ext4 filesystem image");
    }
    if starts(&[0x02, 0x21, 0x4c, 0x18]) || starts(b"070701") || starts(b"070702") {
        return Some("ramdisk (lz4-legacy or cpio)");
    }
    if starts(b"dex\n") {
        return Some("Android dex bytecode");
    }
    if starts(b"PK\x03\x04") && contains(head, b"AndroidManifest.xml") {
        return Some("Android APK");
    }
    None
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

fn has_supported_cli_envelope(value: &Value) -> bool {
    value.get("miko_json").and_then(Value::as_u64) == Some(2)
}

#[cfg(test)]
mod tests {

    #[test]
    fn mount_falls_back_to_read_only_diskutil_when_hdiutil_fails() {
        let mut calls = Vec::new();
        let result = super::attach_dmg(
            std::path::Path::new("/tmp/test image.dmg"),
            std::path::Path::new("/tmp/test mount"),
            |program, args| {
                calls.push((
                    program.to_owned(),
                    args.iter().map(|arg| (*arg).to_owned()).collect::<Vec<_>>(),
                ));
                if program == "hdiutil" {
                    anyhow::bail!("attach denied")
                }
                Ok(())
            },
        );
        assert!(result.is_ok());
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[1].0, "diskutil");
        assert!(calls[1].1.contains(&"--readOnly".to_owned()));
        assert!(calls[1].1.contains(&"/tmp/test image.dmg".to_owned()));
        assert!(calls[1].1.contains(&"/tmp/test mount".to_owned()));
    }

    #[test]
    fn signing_follows_the_identity_dry_run_and_rehearsal() {
        use super::{Signing, signing_mode};
        assert_eq!(
            signing_mode(Some("Developer ID Application: A (T)"), false, false),
            Signing::DeveloperId
        );
        assert!(
            matches!(signing_mode(Some("Developer ID Application: A (T)"), true, false), Signing::AdHoc(m) if m.starts_with("dry run"))
        );
        assert!(matches!(
            signing_mode(None, false, false),
            Signing::AdHoc(m) if m.contains("missing")
        ));
        assert!(matches!(
            signing_mode(Some(""), false, false),
            Signing::AdHoc(_)
        ));
        assert!(
            matches!(signing_mode(Some("Developer ID Application: A (T)"), false, true), Signing::AdHoc(m) if m.starts_with("rehearsal"))
        );
        assert!(matches!(
            signing_mode(None, true, true),
            Signing::AdHoc(m) if m.starts_with("rehearsal")
        ));
    }

    use super::*;

    #[test]
    fn retry_returns_the_first_success_or_the_last_error() {
        let no_wait = std::time::Duration::ZERO;
        let mut calls = 0;
        let ok = retry(3, no_wait, || {
            calls += 1;
            if calls < 3 {
                bail!("Resource busy")
            } else {
                Ok(calls)
            }
        });
        assert_eq!(ok.unwrap(), 3);

        let mut calls = 0;
        let err = retry(3, no_wait, || -> Result<()> {
            calls += 1;
            bail!("busy {calls}")
        });
        assert_eq!(calls, 3);
        assert_eq!(err.unwrap_err().to_string(), "busy 3");
    }

    #[test]
    fn accepts_the_current_cli_json_envelope() {
        assert!(has_supported_cli_envelope(
            &serde_json::json!({"miko_json": 2, "ok": true})
        ));
        assert!(!has_supported_cli_envelope(
            &serde_json::json!({"miko_json": 1, "ok": true})
        ));
        assert!(!has_supported_cli_envelope(
            &serde_json::json!({"ok": true})
        ));
    }

    #[test]
    fn parses_flags() {
        let args = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let o = parse_args(&args(&["--dry-run", "--scan", "--out", "dist"])).unwrap();
        assert_eq!(
            o,
            Options {
                preflight: false,
                dry_run: true,
                scan: true,
                out: Some(PathBuf::from("dist")),
                rehearsal: false,
                edition: Edition::Standard,
                image_source: None,
                help: false,
            }
        );
        let with_img = parse_args(&args(&[
            "--with-image",
            "--image-source",
            "/tmp/img.zip",
            "--scan",
        ]))
        .unwrap();
        assert_eq!(with_img.edition, Edition::WithImage);
        assert_eq!(with_img.image_source, Some(PathBuf::from("/tmp/img.zip")));
        assert_eq!(
            parse_args(&args(&["--all-editions"])).unwrap().edition,
            Edition::All
        );
        assert!(parse_args(&args(&["--image-source", "/tmp/img.zip"])).is_err());
        assert!(parse_args(&args(&["--with-image", "--all-editions"])).is_err());
        assert!(parse_args(&args(&["--preflight", "--with-image"])).is_err());
        assert!(parse_args(&args(&["--preflight"])).unwrap().preflight);
        assert!(parse_args(&args(&["--preflight", "--dry-run"])).is_err());
        assert!(parse_args(&args(&["--out"])).is_err());
        assert!(parse_args(&args(&["--sign"])).is_err());
        assert!(parse_args(&args(&["-h"])).unwrap().help);
    }

    #[test]
    fn rejects_retired_gui_selection() {
        let args = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        for choice in ["slint", "swiftui"] {
            assert!(parse_args(&args(&["--gui", choice])).is_err());
        }
        assert!(parse_args(&args(&["--rehearsal"])).unwrap().rehearsal);
    }

    #[test]
    fn output_dir_defaults_to_artifacts_or_rehearsal() {
        let root = Path::new("/repo");
        let target = Path::new("/repo/target");
        assert_eq!(
            output_dir(root, target, &Options::default()),
            PathBuf::from("/repo/target/release-artifacts")
        );
        let rehearsal = Options {
            rehearsal: true,
            ..Options::default()
        };
        assert_eq!(
            output_dir(root, target, &rehearsal),
            PathBuf::from("/repo/target/release-rehearsal")
        );
        let relative = Options {
            out: Some(PathBuf::from("dist")),
            ..Options::default()
        };
        assert_eq!(
            output_dir(root, target, &relative),
            PathBuf::from("/repo/dist")
        );
        let absolute = Options {
            out: Some(PathBuf::from("/tmp/out")),
            ..Options::default()
        };
        assert_eq!(
            output_dir(root, target, &absolute),
            PathBuf::from("/tmp/out")
        );
        let rehearsal_out = Options {
            out: Some(PathBuf::from("/tmp/out")),
            rehearsal: true,
            ..Options::default()
        };
        assert_eq!(
            output_dir(root, target, &rehearsal_out),
            PathBuf::from("/tmp/out")
        );
    }

    #[test]
    fn forbidden_names() {
        for name in [
            "magisk.apk",
            "magiskinit",
            "libmagisk64.so",
            "emulator",
            "adb",
            "qemu-system-aarch64-headless",
            "kernel-ranchu",
            "system.img",
            "ramdisk.img",
            "userdata-qemu.img",
            "source.properties",
        ] {
            assert!(classify_name(name).is_some(), "{name}");
        }
        for name in [
            "miko",
            "miko.icns",
            "info.plist",
            "license-gpl",
            "notice",
            "disk.img",
        ] {
            assert_eq!(classify_name(name), None, "{name}");
        }
    }

    #[test]
    fn forbidden_content() {
        assert!(classify_content(b"\x7fELF\x02\x01\x01").is_some());
        assert!(classify_content(b"ANDROID!....").is_some());
        assert!(classify_content(&[0x3a, 0xff, 0x26, 0xed, 0, 0]).is_some());
        assert!(classify_content(&[0x02, 0x21, 0x4c, 0x18, 1, 2, 3, 4]).is_some());
        assert!(classify_content(b"070701000493e0").is_some());
        assert!(classify_content(b"dex\n035\0").is_some());
        let mut ext4 = vec![0u8; 2048];
        ext4[1080] = 0x53;
        ext4[1081] = 0xef;
        assert!(classify_content(&ext4).is_some());
        let mut apk = b"PK\x03\x04".to_vec();
        apk.extend_from_slice(b"....AndroidManifest.xml....");
        assert!(classify_content(&apk).is_some());
        // Ours: Mach-O (arm64), a plain zip, plists, text.
        assert_eq!(
            classify_content(&[0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1]),
            None
        );
        assert_eq!(classify_content(b"PK\x03\x04plain.txt"), None);
        assert_eq!(classify_content(b"<?xml version"), None);
        assert_eq!(classify_content(b""), None);
    }

    #[test]
    fn scan_finds_planted_payloads_and_ignores_symlinks() {
        let tmp = std::env::temp_dir().join(format!("miko-scan-{}", std::process::id()));
        let app = tmp.join("miko simulator.app/Contents");
        std::fs::create_dir_all(app.join("MacOS")).unwrap();
        std::fs::write(app.join("MacOS/Miko"), [0xcf, 0xfa, 0xed, 0xfe]).unwrap();
        std::fs::write(app.join("Info.plist"), "<?xml").unwrap();
        assert!(scan_tree(&tmp).unwrap().is_empty());

        std::fs::create_dir_all(app.join("Resources/sdk/platform-tools")).unwrap();
        std::fs::write(app.join("Resources/sdk/platform-tools/adb"), b"x").unwrap();
        std::fs::write(app.join("Resources/payload.bin"), b"\x7fELF\x02").unwrap();
        std::os::unix::fs::symlink("/Applications", tmp.join("Applications")).unwrap();
        let found = scan_tree(&tmp).unwrap();
        std::fs::remove_dir_all(&tmp).unwrap();
        let names: Vec<_> = found
            .iter()
            .map(|f| f.path.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        // Sorted by path; the /Applications symlink is not followed or flagged.
        assert_eq!(names, ["payload.bin", "adb"]);
    }

    #[test]
    fn templates_get_the_version() {
        let p = render_version("<string>@VERSION@</string>", "0.1.0", "t").unwrap();
        assert_eq!(p, "<string>0.1.0</string>");
        assert!(render_version("<string/>", "0.1.0", "t").is_err());
        assert!(render_version("@VERSION@", "0.1.0<x>", "t").is_err());
        let manifest = include_str!("../../packaging/mcp/manifest.json");
        assert!(render_version(manifest, "0.1.0", "manifest.json").is_ok());
        // The production SwiftUI template must carry the fields the release
        // bundle is verified for.
        let template = include_str!("../../packaging/swiftui/Miko-Info.plist.in");
        let rendered = render_version(template, "0.3.1", "Miko-Info.plist.in").unwrap();
        for needle in [
            "ly.miko.Miko",
            "LSMinimumSystemVersion",
            "NSHighResolutionCapable",
            "CFBundleIconFile",
            "<string>0.3.1</string>",
        ] {
            assert!(rendered.contains(needle), "{needle}");
        }
    }

    #[test]
    fn swiftui_release_resources_exist() {
        let root = workspace_root();
        let mut required = vec![
            "apps/miko-swiftui/Resources/Miko.icns".to_owned(),
            "apps/miko-swiftui/Resources/en.lproj/Localizable.strings".to_owned(),
            "apps/miko-swiftui/Resources/zh-Hans.lproj/Localizable.strings".to_owned(),
            "apps/miko-swiftui/build-release.sh".to_owned(),
            "packaging/swiftui/Miko-Info.plist.in".to_owned(),
            "LICENSE-APACHE".to_owned(),
            "apps/miko-swiftui/LICENSE-GPL".to_owned(),
            "NOTICE".to_owned(),
        ];
        for path in required.drain(..) {
            assert!(
                root.join(&path).is_file(),
                "missing release resource {path}"
            );
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn swiftui_release_bundles_the_app_icon() {
        let root = workspace_root();
        let temp = std::env::temp_dir().join(format!(
            "miko-release-art-test-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let bin = temp.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        for helper in ["miko", "miko-center-bridge", "center"] {
            std::fs::write(bin.join(helper), b"test executable").unwrap();
        }
        let app = temp.join("miko simulator.app");
        assemble_swiftui_app(&root, &bin, &bin.join("center"), &app, "0.3.1").unwrap();
        assert_eq!(
            std::fs::read(app.join("Contents/Resources/Miko.icns")).unwrap(),
            std::fs::read(root.join("apps/miko-swiftui/Resources/Miko.icns")).unwrap()
        );
        std::fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn native_gui_is_the_only_ui_source_and_release_entry() {
        let root = workspace_root();
        for retired in [
            "crates/miko-ui",
            "apps/miko-gui",
            "apps/miko-swiftui-prototype",
            "apps/miko-swiftui/Player/main.swift",
            "packaging/macos/Info.plist.in",
        ] {
            assert!(
                !root.join(retired).exists(),
                "retired UI source returned: {retired}"
            );
        }
        let manifest = std::fs::read_to_string(root.join("Cargo.toml")).unwrap();
        assert!(!manifest.contains("crates/miko-ui") && !manifest.contains("apps/miko-gui"));
        assert!(!manifest.lines().any(|line| line.starts_with("slint =")));
        let license = std::fs::read_to_string(root.join("apps/miko-swiftui/LICENSE-GPL")).unwrap();
        assert!(license.contains("GNU GENERAL PUBLIC LICENSE"));
        let entry =
            std::fs::read_to_string(root.join("apps/miko-swiftui/Center/main.swift")).unwrap();
        assert!(entry.contains("Contents/Helpers") && !entry.contains("test-package"));
    }

    #[test]
    fn evidence_groups_consecutive_sections() {
        let mut evidence = Evidence::default();
        evidence.line("A", "- one");
        evidence.line("A", "- two");
        evidence.line("B", "- three");
        evidence.line("A", "- four");
        assert_eq!(evidence.blocks.len(), 3);
        assert_eq!(evidence.blocks[0].1, ["- one", "- two"]);
        assert_eq!(evidence.blocks[2].1, ["- four"]);
    }
}
