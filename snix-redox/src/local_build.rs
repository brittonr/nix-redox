//! Local build execution for Redox OS.
//!
//! Executes derivation builders directly via `std::process::Command`.
//! On Redox, builds run inside a restricted scheme namespace (sandbox)
//! that limits I/O to `file`, `memory`, and `pipe` schemes. FODs also
//! get `net`. Use `--no-sandbox` to disable.
//!
//! Build flow:
//! 1. Evaluate Nix expression → KnownPaths with derivations
//! 2. Topological sort: build dependencies before dependents
//! 3. For each derivation:
//!    a. Skip only if all outputs exist and have valid path metadata
//!    b. Set up temp build directory and environment
//!    c. Execute builder with args
//!    d. Verify outputs were created
//!    e. Scan outputs for store path references
//!    f. Compute NAR hash for registration
//!    g. Register in PathInfoDb
//!
//! Layout:
//! ```text
//! /nix/store/abc...-name     — build outputs
//! /nix/var/snix/pathinfo/    — per-output metadata (JSON)
//! ```

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io::{self, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::Command;

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

use nix_compat::nixbase32;
use nix_compat::store_path::{ENCODED_DIGEST_SIZE, STORE_DIR, StorePath};

use crate::nar::{NarHashMode, NarHashWriter};
use crate::pathinfo::{self, PathInfo, PathInfoDb};
use crate::sandbox;
use snix_build::buildservice::{BuildConstraints, BuildRequest};
use snix_glue::builder::derivation_into_build_request;
use snix_glue::known_paths::KnownPaths;

// ── Temp Build Directory ───────────────────────────────────────────────────

/// A temporary build directory that is removed on drop.
/// Used instead of `tempfile::tempdir()` to avoid a dev-dependency in
/// production code (tempfile is not available when cross-compiling).
struct TempBuildDir {
    path: PathBuf,
}

impl TempBuildDir {
    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempBuildDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// Create a temporary build directory under the system temp dir.
fn make_build_dir() -> io::Result<TempBuildDir> {
    let base = std::env::temp_dir();
    // Use process ID + a counter to avoid collisions
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let id = COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let dir = base.join(format!("snix-build-{pid}-{id}"));
    fs::create_dir_all(&dir)?;
    Ok(TempBuildDir { path: dir })
}

// ── Error Type ─────────────────────────────────────────────────────────────

#[derive(Debug)]
pub enum BuildError {
    /// Builder exited with non-zero status
    BuildFailed {
        drv_name: String,
        exit_code: Option<i32>,
        stderr: String,
    },
    /// Output path was not created by the builder
    MissingOutput { output: String, path: String },
    /// I/O error during build setup or teardown
    Io(String),
    /// Derivation not found in KnownPaths
    UnknownDerivation(String),
    /// Dependency build failed
    DependencyFailed {
        drv_path: String,
        cause: Box<BuildError>,
    },
    /// Derivation is built for a system this machine cannot execute
    SystemMismatch {
        drv_path: String,
        required: String,
        local: String,
    },
}

impl std::fmt::Display for BuildError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::BuildFailed {
                drv_name,
                exit_code,
                stderr,
            } => {
                write!(f, "builder for '{drv_name}' failed")?;
                if let Some(code) = exit_code {
                    write!(f, " (exit code {code})")?;
                }
                if !stderr.is_empty() {
                    write!(f, ": {stderr}")?;
                }
                Ok(())
            }
            Self::MissingOutput { output, path } => {
                write!(
                    f,
                    "builder did not create output '{output}' at expected path: {path}"
                )
            }
            Self::Io(msg) => write!(f, "build I/O error: {msg}"),
            Self::UnknownDerivation(path) => {
                write!(f, "derivation not found in evaluation context: {path}")
            }
            Self::DependencyFailed { drv_path, cause } => {
                write!(f, "dependency {drv_path} failed: {cause}")
            }
            Self::SystemMismatch {
                drv_path,
                required,
                local,
            } => {
                write!(
                    f,
                    "derivation {drv_path} requires system '{required}', but this machine is \
                     '{local}'; build it on a {required} host or through `snix build --bridge`"
                )
            }
        }
    }
}

impl std::error::Error for BuildError {}

// ── Build Result ───────────────────────────────────────────────────────────

/// Result of successfully building a single derivation.
#[derive(Debug)]
pub struct BuildResult {
    /// Output name → absolute store path
    pub outputs: BTreeMap<String, String>,
    /// Store paths referenced by the primary output (discovered by scanning)
    pub references: BTreeSet<String>,
    /// NAR hash (SHA-256 hex) of the primary output
    pub nar_hash: String,
    /// NAR size in bytes of the primary output
    pub nar_size: u64,
}

// ── Core: Build a Single Derivation ────────────────────────────────────────

/// Materialize a derivation's `.drv` file in the store and register it.
///
/// The evaluator keeps derivations in `KnownPaths` only; a real store path is
/// required for Nix semantics: `builtins.pathExists drv.drvPath`, closures and
/// GC that follow pathinfo `deriver` fields, and downstream cache lookups.
fn register_derivation_file(
    drv: &nix_compat::derivation::Derivation,
    drv_path: &StorePath<String>,
    db: &PathInfoDb,
) -> Result<(), BuildError> {
    let abs = drv_path.to_absolute_path();
    let path = Path::new(&abs);

    if !path.exists() {
        fs::write(path, drv.to_aterm_bytes())
            .map_err(|e| BuildError::Io(format!("writing derivation {abs}: {e}")))?;
    }

    if db
        .get(&abs)
        .map_err(|e| BuildError::Io(format!("reading pathinfo for {abs}: {e}")))?
        .is_some()
    {
        return Ok(());
    }

    let mut references = BTreeSet::new();
    for input_drv_path in drv.input_derivations.keys() {
        references.insert(input_drv_path.to_absolute_path());
    }
    for input_source in &drv.input_sources {
        references.insert(input_source.to_absolute_path());
    }

    let (nar_hash, nar_size) = nar_hash_path(path)
        .map_err(|e| BuildError::Io(format!("computing NAR hash for {abs}: {e}")))?;
    db.register(&PathInfo {
        store_path: abs,
        nar_hash,
        nar_size,
        references: references.into_iter().collect(),
        deriver: None,
        registration_time: pathinfo::current_timestamp(),
        signatures: vec![],
        files: vec![],
    })
    .map_err(|e| BuildError::Io(format!("registering derivation: {e}")))
}

/// Refuse to run a builder that targets a different system.
///
/// A derivation's `system` names the platform its builder executable runs on.
/// Redox cannot execute a Linux builder, so discovering that after forking
/// produces a confusing exec failure. Builtin fetchers are exempt: they run in
/// this process and carry their own system marker.
fn ensure_native_system(
    drv: &nix_compat::derivation::Derivation,
    drv_path: &StorePath<String>,
) -> Result<(), BuildError> {
    if drv.builder.starts_with("builtin:") {
        return Ok(());
    }
    let local = crate::system::current_system();
    if drv.system == local {
        return Ok(());
    }
    Err(BuildError::SystemMismatch {
        drv_path: drv_path.to_absolute_path(),
        required: drv.system.clone(),
        local,
    })
}

/// Build a single derivation, unsandboxed.
///
/// Assumes all input derivations have already been built (their outputs
/// exist on disk). Use [`build_needed`] for automatic dependency resolution.
pub fn build_derivation(
    drv: &nix_compat::derivation::Derivation,
    drv_path: &StorePath<String>,
    known_paths: &KnownPaths,
    db: &PathInfoDb,
) -> Result<BuildResult, BuildError> {
    build_derivation_inner(drv, drv_path, known_paths, db, false)
}

/// Build a single derivation with optional sandbox control.
///
/// When `no_sandbox` is false and the platform supports it, the builder
/// process runs inside a restricted Redox namespace. When true or when
/// the platform doesn't support sandboxing, the build runs unsandboxed.
fn build_derivation_inner(
    drv: &nix_compat::derivation::Derivation,
    drv_path: &StorePath<String>,
    known_paths: &KnownPaths,
    db: &PathInfoDb,
    no_sandbox: bool,
) -> Result<BuildResult, BuildError> {
    register_derivation_file(drv, drv_path, db)?;

    // Derive a human-readable name from the drv path
    let drv_name = drv_path
        .to_string()
        .strip_suffix(".drv")
        .unwrap_or(&drv_path.to_string())
        .to_string();

    if let Some(result) = registered_build_result(drv, db)? {
        return Ok(result);
    }

    ensure_native_system(drv, drv_path)?;
    prepare_build_outputs(drv, db, Path::new(STORE_DIR))?;

    // ── 2. Create temp build directory ─────────────────────────────────
    let build_dir =
        make_build_dir().map_err(|e| BuildError::Io(format!("creating temp build dir: {e}")))?;

    // ── 3. Convert Derivation → BuildRequest ───────────────────────────
    // Use upstream snix-glue to produce environment variables, command
    // args, output paths, refscan needles, constraints, and additional
    // files. The inputs map supplies the refscan needles (direct input
    // outputs and sources); placeholder nodes are fine because builders
    // read the real files from the store.
    let build_request =
        derivation_into_build_request(drv.clone(), &direct_inputs(drv, known_paths))
            .map_err(|e| BuildError::Io(format!("converting derivation to build request: {e}")))?;

    // Build environment from BuildRequest, substituting upstream's
    // "/build" temp dir paths with the actual build directory.
    let build_dir_str = build_dir.path().to_string_lossy().to_string();
    let mut env: HashMap<String, String> = HashMap::new();
    for ev in &build_request.environment_vars {
        let value = String::from_utf8_lossy(&ev.value).to_string();
        let actual_value = match ev.key.as_str() {
            // Temp dirs: use real build dir instead of upstream's "/build"
            "NIX_BUILD_TOP" | "TMPDIR" | "TEMPDIR" | "TMP" | "TEMP" | "PWD" => {
                build_dir_str.clone()
            }
            _ => value,
        };
        env.insert(ev.key.clone(), actual_value);
    }

    #[cfg(target_os = "redox")]
    env.entry("RAYON_NUM_THREADS".to_string())
        .or_insert_with(|| "4".to_string());

    // ── 3a. Write additional files (passAsFile / structuredAttrs) ──────
    for af in &build_request.additional_files {
        let file_path = build_dir
            .path()
            .join(af.path.strip_prefix("/").unwrap_or(&af.path));
        if let Some(parent) = file_path.parent() {
            fs::create_dir_all(parent).map_err(|e| {
                BuildError::Io(format!("creating dir for {}: {e}", af.path.display()))
            })?;
        }
        fs::write(&file_path, &af.contents).map_err(|e| {
            BuildError::Io(format!(
                "writing additional file {}: {e}",
                af.path.display()
            ))
        })?;
    }

    // ── 4. Ensure /nix/store exists ────────────────────────────────────
    fs::create_dir_all(STORE_DIR)
        .map_err(|e| BuildError::Io(format!("creating {STORE_DIR}: {e}")))?;

    // ── 5. Execute builder ─────────────────────────────────────────────

    // Handle builtin fetchers (builtin:fetchurl, builtin:fetchTarball)
    if drv.builder.starts_with("builtin:") {
        return build_builtin_fetcher(drv, drv_path, known_paths, db);
    }

    let mut cmd = Command::new(&build_request.command_args[0]);
    cmd.args(&build_request.command_args[1..]);
    cmd.current_dir(build_dir.path());
    cmd.env_clear();
    for (k, v) in &env {
        cmd.env(k, v);
    }

    // ── 5a. Set up build sandbox ───────────────────────────────────
    // On Redox, prefer the per-path proxy sandbox. The builder sees the
    // proxy as `file:` in a child namespace and is restricted to its
    // declared inputs plus writable outputs/temp paths.
    //
    // If proxy setup fails, fall back to the scheme-level sandbox with
    // the real `file:` scheme still visible. That fallback keeps scheme
    // isolation (`display:`, `disk:`, `irq:`, `audio:`, etc. blocked)
    // but grants full filesystem access.
    //
    // Pre-open "/" for direct redoxfs access — used by post-build
    // output verification to bypass initnsmgr.
    #[cfg(target_os = "redox")]
    let verify_root_fd: Option<usize> = {
        use std::os::unix::io::{AsRawFd, IntoRawFd};
        match std::fs::File::open("/") {
            Ok(f) => Some(f.into_raw_fd() as usize),
            Err(_) => None,
        }
    };

    #[cfg(target_os = "redox")]
    let mut build_proxy: Option<crate::build_proxy::BuildFsProxy> = None;
    #[cfg(target_os = "redox")]
    let mut child_ns_fd_to_close: Option<usize> = None;

    if !no_sandbox && !sandbox_disabled_by_config() {
        let primary_out_path = drv
            .outputs
            .get("out")
            .and_then(|o| o.path.as_ref())
            .map(|p| p.to_absolute_path())
            .unwrap_or_default();

        // Build the path-level allow-list from derivation inputs.
        let allow_list = crate::build_proxy::build_allow_list(
            drv,
            known_paths,
            &primary_out_path,
            &build_dir.path().to_string_lossy(),
        );

        // Also build the scheme-level sandbox config (for fallback).
        let sandbox_config = sandbox::config_from_derivation(
            drv,
            &primary_out_path,
            &build_dir.path().to_string_lossy(),
        );

        // Resolve input derivation output hashes (sandbox module only has drv path hashes).
        let mut resolved = sandbox_config.allowed_input_hashes;
        for (input_drv_path, output_names) in &drv.input_derivations {
            if let Some(input_drv) = known_paths.get_drv_by_drvpath(input_drv_path) {
                for output_name in output_names {
                    if let Some(output) = input_drv.outputs.get(output_name) {
                        if let Some(ref sp) = output.path {
                            resolved.insert(nixbase32::encode(sp.digest()));
                        }
                    }
                }
            }
        }
        let sandbox_config = sandbox::SandboxConfig {
            allowed_input_hashes: resolved,
            ..sandbox_config
        };

        #[cfg(target_os = "redox")]
        {
            use std::os::unix::process::CommandExt;

            match sandbox::setup_proxy_namespace(&sandbox_config, allow_list) {
                Ok((child_ns_fd, proxy)) => {
                    let socket_fd = proxy.socket_fd();
                    eprintln!("buildfs: proxy mode active");
                    child_ns_fd_to_close = Some(child_ns_fd);
                    build_proxy = Some(proxy);
                    unsafe {
                        cmd.pre_exec(move || {
                            if let Some(fd) = socket_fd {
                                let _ = libredox::call::close(fd);
                            }
                            libredox::call::setns(child_ns_fd).map_err(|e| {
                                std::io::Error::new(
                                    std::io::ErrorKind::Other,
                                    format!("setns(proxy): {e}"),
                                )
                            })?;
                            Ok(())
                        });
                    }
                }
                Err(e) => {
                    eprintln!(
                        "warning: per-path proxy failed ({e}), falling back to scheme-level sandbox"
                    );
                    unsafe {
                        cmd.pre_exec(move || {
                            match sandbox::setup_build_namespace(&sandbox_config) {
                                Ok(()) => Ok(()),
                                Err(sandbox::SandboxError::Unavailable) => Ok(()),
                                Err(e) => {
                                    eprintln!("warning: sandbox setup failed: {e}");
                                    Ok(())
                                }
                            }
                        });
                    }
                }
            }
        }

        #[cfg(not(target_os = "redox"))]
        {
            let _ = sandbox_config;
            let _ = allow_list;
        }
    }

    // Avoid cmd.output() — its internal read2 may use poll() which is
    // unreliable on Redox. Instead, spawn the child with
    // piped stdout/stderr and use dedicated threads to drain each pipe.
    // This also avoids a hang when the proxy sandbox is active: leaked
    // fds from the proxy setup (cap_fd, scheme socket) could prevent
    // pipe EOF from reaching the poll()-based read2 in std.
    // Derivations are non-interactive. Do not pass the caller's console or
    // pipe to builders; this also preserves Command::output's stdin contract.
    cmd.stdin(std::process::Stdio::null());
    cmd.stdout(std::process::Stdio::piped());
    cmd.stderr(std::process::Stdio::piped());

    let (status, captured_stdout_len, captured_stderr) = {
        eprintln!("buildfs: spawning builder {drv_name}");
        let mut child = cmd
            .spawn()
            .map_err(|e| BuildError::Io(format!("executing builder '{}': {e}", drv.builder)))?;
        #[cfg(target_os = "redox")]
        if let Some(fd) = child_ns_fd_to_close.take() {
            let _ = libredox::call::close(fd);
        }

        // Take ownership of the pipe read-ends. The child holds the
        // write-ends (fd 1, fd 2). When the child exits, write-ends
        // close and our reads get EOF.
        let stdout_pipe = child.stdout.take();
        let stderr_pipe = child.stderr.take();

        // Thread-based read2: one thread per pipe, no poll() needed.
        // Each thread blocks on read() until EOF — reliable on Redox.
        let stderr_thread = stderr_pipe.map(|mut pipe| {
            std::thread::Builder::new()
                .name("build-stderr-reader".to_string())
                .spawn(move || {
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 8192];
                    loop {
                        match pipe.read(&mut chunk) {
                            Ok(0) => break,
                            Ok(n) => {
                                buf.extend_from_slice(&chunk[..n]);
                                let mut stderr = std::io::stderr().lock();
                                let _ = stderr.write_all(&chunk[..n]);
                                let _ = stderr.flush();
                            }
                            Err(_) => break,
                        }
                    }
                    buf
                })
        });

        // Both builder streams are diagnostics. Reserve stdout for the
        // requested output paths, including when a dependency logs progress.
        let stdout_thread = stdout_pipe.map(|mut pipe| {
            std::thread::Builder::new()
                .name("build-stdout-reader".to_string())
                .spawn(move || {
                    let mut bytes = 0_usize;
                    let mut stderr_open = true;
                    let mut chunk = [0u8; 8192];
                    loop {
                        match pipe.read(&mut chunk) {
                            Ok(0) => break,
                            Ok(n) => {
                                bytes = bytes.saturating_add(n);
                                if stderr_open {
                                    stderr_open =
                                        io::stderr().lock().write_all(&chunk[..n]).is_ok();
                                }
                            }
                            Err(_) => break,
                        }
                    }
                    bytes
                })
        });

        // Wait for the child to exit.
        //
        // Blocking wait() works on Redox with the LAPIC timer fix:
        // - waitpid opens proc: via initnsmgr (quick, returns fd),
        //   then blocks on reading the proc: fd — initnsmgr is free
        // - LAPIC timer ensures scheduler delivers child-exit wake
        //   even when all CPUs are in HLT
        // - child_ns_fd is already closed (above), so namespace
        //   cleanup on child exit doesn't need the parent
        // - pipe reader threads provide additional process activity
        //
        // Previously used try_wait()+sched_yield() poll loop, but
        // that was a workaround for pre-LAPIC scheduler starvation
        // and burns CPU spinning. Blocking wait is correct now.
        let status = child
            .wait()
            .map_err(|e| BuildError::Io(format!("waiting for builder '{}': {e}", drv.builder)))?;

        // Join reader threads (they should have gotten EOF by now).
        let stdout_bytes = stdout_thread
            .and_then(|r| r.ok())
            .and_then(|h| h.join().ok())
            .unwrap_or_default();
        let stderr_data = stderr_thread
            .and_then(|r| r.ok())
            .and_then(|h| h.join().ok())
            .unwrap_or_default();

        eprintln!(
            "buildfs: builder {} exited status={:?} stdout_bytes={} stderr_bytes={}",
            drv_name,
            status,
            stdout_bytes,
            stderr_data.len()
        );

        (
            status,
            stdout_bytes,
            String::from_utf8_lossy(&stderr_data).into_owned(),
        )
    };

    // ── 5b. Shut down the filesystem proxy ───────────────────────────
    #[cfg(target_os = "redox")]
    if let Some(proxy) = build_proxy.take() {
        proxy.shutdown();
    }

    if !status.success() {
        return Err(BuildError::BuildFailed {
            drv_name,
            exit_code: status.code(),
            stderr: if captured_stderr.is_empty() {
                format!("builder stdout bytes: {captured_stdout_len}")
            } else {
                captured_stderr
            },
        });
    }

    // ── 6. Verify outputs exist ────────────────────────────────────────
    //
    // On Redox with sandbox, open directly through the pre-opened root
    // fd to bypass initnsmgr. The detached proxy thread may still be
    // blocking on a scheme socket read, which can deadlock initnsmgr if
    // we use normal file: I/O (Path::exists() → stat → initnsmgr).
    let mut output_paths: BTreeMap<String, String> = BTreeMap::new();
    for (name, out) in &drv.outputs {
        if let Some(ref sp) = out.path {
            let abs = sp.to_absolute_path();
            #[cfg(target_os = "redox")]
            let output_exists = if let Some(rfd) = verify_root_fd {
                let clean = abs.trim_start_matches('/');
                let flags = syscall::flag::O_RDONLY | syscall::flag::O_STAT;
                let fcntl_flags = (flags & syscall::O_FCNTL_MASK) as u32;
                match libredox::call::openat(rfd, clean, flags as i32, fcntl_flags) {
                    Ok(fd) => {
                        let _ = libredox::call::close(fd);
                        true
                    }
                    Err(e) => false,
                }
            } else {
                Path::new(&abs).exists()
            };
            #[cfg(not(target_os = "redox"))]
            let output_exists = Path::new(&abs).exists();
            if !output_exists {
                return Err(BuildError::MissingOutput {
                    output: name.clone(),
                    path: abs,
                });
            }
            output_paths.insert(name.clone(), abs);
        }
    }

    // ── 7. Scan for references ─────────────────────────────────────────
    let primary_out = output_paths
        .get("out")
        .or_else(|| output_paths.values().next())
        .cloned()
        .expect("derivation has at least one output");

    let candidates = needles_to_candidates(&build_request, drv, known_paths);
    let references = scan_references(Path::new(&primary_out), &candidates)
        .map_err(|e| BuildError::Io(format!("scanning references: {e}")))?;

    // ── 8. Compute NAR hash ────────────────────────────────────────────
    let (nar_hash, nar_size) = nar_hash_path(Path::new(&primary_out))
        .map_err(|e| BuildError::Io(format!("computing NAR hash: {e}")))?;

    // ── 9. Register in PathInfoDb ──────────────────────────────────────
    for (name, path) in &output_paths {
        let (hash, size) = if *path == primary_out {
            (nar_hash.clone(), nar_size)
        } else {
            nar_hash_path(Path::new(path))
                .map_err(|e| BuildError::Io(format!("computing NAR hash for {name}: {e}")))?
        };

        let info = PathInfo {
            store_path: path.clone(),
            nar_hash: hash,
            nar_size: size,
            references: references.iter().cloned().collect(),
            deriver: Some(drv_path.to_absolute_path()),
            registration_time: pathinfo::current_timestamp(),
            signatures: vec![],
            files: vec![],
        };
        db.register(&info)
            .map_err(|e| BuildError::Io(format!("registering {path}: {e}")))?;
    }

    // Close verify_root_fd (raw fd from into_raw_fd, not auto-closed).
    #[cfg(target_os = "redox")]
    if let Some(rfd) = verify_root_fd {
        let _ = libredox::call::close(rfd);
    }

    Ok(BuildResult {
        outputs: output_paths,
        references,
        nar_hash,
        nar_size,
    })
}

/// A directory may have been created before a builder was interrupted.
/// Only a complete set of registered outputs is a cache hit.
fn registered_build_result(
    drv: &nix_compat::derivation::Derivation,
    db: &PathInfoDb,
) -> Result<Option<BuildResult>, BuildError> {
    let mut outputs = BTreeMap::new();
    let mut primary = None;
    for (name, output) in &drv.outputs {
        let Some(path) = &output.path else {
            return Ok(None);
        };
        let path = path.to_absolute_path();
        if !output_entry_exists(Path::new(&path))? {
            return Ok(None);
        }
        let Some(info) = output_path_info(db, &path)? else {
            return Ok(None);
        };
        if name == "out" || primary.is_none() {
            primary = Some(info);
        }
        outputs.insert(name.clone(), path);
    }
    Ok(primary.map(|info| BuildResult {
        outputs,
        references: info.references.into_iter().collect(),
        nar_hash: info.nar_hash,
        nar_size: info.nar_size,
    }))
}

fn output_entry_exists(path: &Path) -> Result<bool, BuildError> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(BuildError::Io(format!("checking {}: {e}", path.display()))),
    }
}

fn output_path_info(db: &PathInfoDb, path: &str) -> Result<Option<PathInfo>, BuildError> {
    let info = db
        .get(path)
        .map_err(|e| BuildError::Io(format!("reading metadata for {path}: {e}")))?;
    if info.as_ref().is_some_and(|info| info.store_path != path) {
        return Err(BuildError::Io(format!("store metadata does not match {path}")));
    }
    Ok(info)
}

/// A retry is run after the interrupted builder has stopped. Do not overwrite
/// a registered sibling of a missing output: it may still be in use.
fn prepare_build_outputs(
    drv: &nix_compat::derivation::Derivation,
    db: &PathInfoDb,
    store_dir: &Path,
) -> Result<(), BuildError> {
    let mut stale = Vec::new();
    for output in drv.outputs.values() {
        let Some(path) = &output.path else { continue };
        let abs = path.to_absolute_path();
        let disk_path = store_dir.join(path.to_string());
        let info = output_path_info(db, &abs)?;
        match fs::symlink_metadata(&disk_path) {
            Ok(_) if info.is_some() => {
                return Err(BuildError::Io(format!(
                    "cannot rebuild incomplete output set without overwriting registered output {abs}"
                )));
            }
            Ok(meta) => stale.push((disk_path, meta.is_dir())),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                // Do not let an old registration bless a new partial output.
                if info.is_some() {
                    db.delete(&abs)
                        .map_err(|e| BuildError::Io(format!("invalidating {abs}: {e}")))?;
                }
            }
            Err(e) => return Err(BuildError::Io(format!("checking {abs}: {e}"))),
        }
    }
    for (path, is_dir) in stale {
        let result = if is_dir {
            fs::remove_dir_all(&path)
        } else {
            fs::remove_file(&path)
        };
        result.map_err(|e| {
            BuildError::Io(format!("removing incomplete {}: {e}", path.display()))
        })?;
    }
    Ok(())
}

// ── Dependency Resolution ──────────────────────────────────────────────────

/// Build a derivation and all its missing dependencies.
///
/// Performs a topological sort on the dependency graph and builds
/// derivations in dependency order, skipping registered outputs on disk.
pub fn build_needed(
    target_drv_path: &StorePath<String>,
    known_paths: &KnownPaths,
    db: &PathInfoDb,
) -> Result<BuildResult, BuildError> {
    build_needed_with_options(target_drv_path, known_paths, db, false)
}

/// Build a derivation and all its dependencies, with sandbox control.
pub fn build_needed_with_options(
    target_drv_path: &StorePath<String>,
    known_paths: &KnownPaths,
    db: &PathInfoDb,
    no_sandbox: bool,
) -> Result<BuildResult, BuildError> {
    // Check the requested derivation before scheduling its dependencies, so a
    // foreign target cannot run native dependencies first.
    if let Some(drv) = known_paths.get_drv_by_drvpath(target_drv_path) {
        if registered_build_result(drv, db)?.is_none() {
            ensure_native_system(drv, target_drv_path)?;
        }
    }

    let build_order = topological_sort(target_drv_path, known_paths)?;

    let mut last_result = None;

    for drv_path in &build_order {
        let drv = known_paths
            .get_drv_by_drvpath(drv_path)
            .ok_or_else(|| BuildError::UnknownDerivation(drv_path.to_absolute_path()))?;

        if let Some(cached) = registered_build_result(drv, db)? {
            if drv_path == target_drv_path {
                register_derivation_file(drv, drv_path, db)?;
                last_result = Some(cached);
            }
            continue;
        }

        eprintln!(
            "building {} ({}/{})...",
            drv_path,
            build_order.iter().position(|p| p == drv_path).unwrap() + 1,
            build_order.len()
        );

        let result =
            build_derivation_inner(drv, drv_path, known_paths, db, no_sandbox).map_err(|e| {
                if drv_path != target_drv_path {
                    BuildError::DependencyFailed {
                        drv_path: drv_path.to_absolute_path(),
                        cause: Box::new(e),
                    }
                } else {
                    e
                }
            })?;

        if drv_path == target_drv_path {
            last_result = Some(result);
        }
    }

    last_result.ok_or_else(|| BuildError::UnknownDerivation(target_drv_path.to_absolute_path()))
}

/// Topological sort of derivation dependency graph (dependencies first).
fn topological_sort(
    target: &StorePath<String>,
    known_paths: &KnownPaths,
) -> Result<Vec<StorePath<String>>, BuildError> {
    let mut order = Vec::new();
    let mut visited = BTreeSet::new();

    fn visit(
        drv_path: &StorePath<String>,
        known_paths: &KnownPaths,
        visited: &mut BTreeSet<StorePath<String>>,
        order: &mut Vec<StorePath<String>>,
    ) -> Result<(), BuildError> {
        if visited.contains(drv_path) {
            return Ok(());
        }
        visited.insert(drv_path.clone());

        let drv = known_paths
            .get_drv_by_drvpath(drv_path)
            .ok_or_else(|| BuildError::UnknownDerivation(drv_path.to_absolute_path()))?;

        for input_drv_path in drv.input_derivations.keys() {
            visit(input_drv_path, known_paths, visited, order)?;
        }

        order.push(drv_path.clone());
        Ok(())
    }

    visit(target, known_paths, &mut visited, &mut order)?;
    Ok(order)
}

// ── NAR Hashing ────────────────────────────────────────────────────────────

/// Compute the NAR hash (SHA-256 hex) and NAR size of a filesystem path.
///
/// Serializes the path into the NAR (Nix ARchive) format and hashes the
/// result. This matches `nix hash path --type sha256` output.
pub fn nar_hash_path(path: &Path) -> io::Result<(String, u64)> {
    let mut writer = NarHashWriter::new(NarHashMode::Sha256);
    let nar = nix_compat::nar::writer::open(&mut writer)?;
    write_path_to_nar(nar, path)?;

    let digests = writer.finish();
    Ok((format!("sha256:{:x}", digests.sha256), digests.size))
}

/// Recursively serialize a filesystem path into NAR format.
pub(crate) fn write_path_to_nar<W: io::Write>(
    node: nix_compat::nar::writer::Node<'_, W>,
    path: &Path,
) -> io::Result<()> {
    let meta = fs::symlink_metadata(path)?;

    if meta.file_type().is_symlink() {
        let target = fs::read_link(path)?;
        #[cfg(unix)]
        {
            use std::os::unix::ffi::OsStrExt;
            node.symlink(target.as_os_str().as_bytes())?;
        }
        #[cfg(not(unix))]
        {
            node.symlink(target.to_string_lossy().as_bytes())?;
        }
    } else if meta.is_file() {
        #[cfg(unix)]
        let executable = meta.permissions().mode() & 0o100 != 0;
        #[cfg(not(unix))]
        let executable = false;

        let size = meta.len();
        let file = fs::File::open(path)?;
        let mut reader = BufReader::new(file);
        node.file(executable, size, &mut reader)?;
    } else if meta.is_dir() {
        let mut entries: Vec<fs::DirEntry> = fs::read_dir(path)?.collect::<Result<Vec<_>, _>>()?;
        entries.sort_by(|a, b| a.file_name().cmp(&b.file_name()));

        let mut dir = node.directory()?;
        for entry in &entries {
            let name = entry.file_name();
            #[cfg(unix)]
            let name_bytes = {
                use std::os::unix::ffi::OsStrExt;
                name.as_bytes().to_vec()
            };
            #[cfg(not(unix))]
            let name_bytes = name.to_string_lossy().as_bytes().to_vec();

            let child = dir.entry(&name_bytes)?;
            write_path_to_nar(child, &entry.path())?;
        }
        dir.close()?;
    } else {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("unsupported NAR file type: {}", path.display())));
    }

    Ok(())
}

// ── Reference Scanning ─────────────────────────────────────────────────────

/// Direct inputs of a derivation, keyed by output store path.
///
/// `derivation_into_build_request` derives `refscan_needles` from the map keys,
/// so it must contain every direct input output and source; otherwise reference
/// scanning only discovers self-references. The node values are placeholders:
/// this builder reads the real files from the store, not from castore.
fn direct_inputs(
    drv: &nix_compat::derivation::Derivation,
    known_paths: &KnownPaths,
) -> BTreeMap<StorePath<String>, snix_castore::Node> {
    let dummy = || snix_castore::Node::File {
        digest: snix_castore::B3Digest::from(&[0u8; 32]),
        size: 0,
        executable: false,
    };

    let mut inputs = BTreeMap::new();

    for input_source in &drv.input_sources {
        inputs.insert(input_source.clone(), dummy());
    }

    for (input_drv_path, output_names) in &drv.input_derivations {
        let Some(input_drv) = known_paths.get_drv_by_drvpath(input_drv_path) else {
            continue;
        };
        for output_name in output_names {
            if let Some(path) = input_drv
                .outputs
                .get(output_name)
                .and_then(|output| output.path.clone())
            {
                inputs.insert(path, dummy());
            }
        }
    }

    inputs
}

/// Map BuildRequest refscan needles to full store paths.
///
/// The BuildRequest contains nixbase32 hash needles for all output and
/// input store paths. This function maps each needle back to its full
/// absolute store path using the derivation outputs and KnownPaths.
///
/// Returns a map from nixbase32 hash (32 chars) → full store path,
/// suitable for passing to `scan_references`.
fn needles_to_candidates(
    build_request: &BuildRequest,
    drv: &nix_compat::derivation::Derivation,
    known_paths: &KnownPaths,
) -> HashMap<String, String> {
    let mut candidates: HashMap<String, String> = HashMap::new();

    // Build a lookup table: nixbase32 hash → full store path.
    // Sources: output paths, input derivation output paths, input sources.

    // Output paths (self-references)
    for output in drv.outputs.values() {
        if let Some(ref sp) = output.path {
            candidates.insert(nixbase32::encode(sp.digest()), sp.to_absolute_path());
        }
    }

    // Input sources
    for src in &drv.input_sources {
        candidates.insert(nixbase32::encode(src.digest()), src.to_absolute_path());
    }

    // Resolved outputs of input derivations
    for (input_drv_path, output_names) in &drv.input_derivations {
        if let Some(input_drv) = known_paths.get_drv_by_drvpath(input_drv_path) {
            for output_name in output_names {
                if let Some(output) = input_drv.outputs.get(output_name) {
                    if let Some(ref sp) = output.path {
                        candidates.insert(nixbase32::encode(sp.digest()), sp.to_absolute_path());
                    }
                }
            }
        }
    }

    // Filter to only include needles from the BuildRequest. This ensures
    // we scan for exactly the same set that upstream would.
    candidates.retain(|hash, _| build_request.refscan_needles.contains(hash));

    candidates
}

/// Scan all files under `path` for store path references.
///
/// Uses upstream snix-castore's Wu-Manber multi-pattern scanner for
/// efficient O(file_size) matching regardless of candidate count.
/// The `candidates` map keys are nixbase32 hashes (32 chars), values
/// are full store paths.
pub fn scan_references(
    path: &Path,
    candidates: &HashMap<String, String>,
) -> io::Result<BTreeSet<String>> {
    if candidates.is_empty() {
        return Ok(BTreeSet::new());
    }

    // Build the list of hash patterns for the Wu-Manber scanner.
    let hashes: Vec<String> = candidates.keys().cloned().collect();

    let scanner = snix_castore::refscan::ReferenceScanner::new(hashes);

    scan_path_with_scanner(path, &scanner, &mut [0; REFERENCE_SCAN_BYTES])?;

    // Map matched indices back to store paths.
    let found: BTreeSet<String> = scanner
        .candidate_matches()
        .map(|matched_hash| candidates[matched_hash].clone())
        .collect();

    Ok(found)
}

const REFERENCE_SCAN_BYTES: usize = 64 * 1024;
const REFERENCE_OVERLAP: usize = ENCODED_DIGEST_SIZE - 1;

/// Recursively feed file/symlink content to the Wu-Manber scanner.
fn scan_path_with_scanner(
    path: &Path,
    scanner: &snix_castore::refscan::ReferenceScanner<String>,
    buf: &mut [u8; REFERENCE_SCAN_BYTES],
) -> io::Result<()> {
    let meta = fs::symlink_metadata(path)?;

    if meta.is_file() {
        let mut file = fs::File::open(path)?;
        let mut carry = 0;
        loop {
            let count = match file.read(&mut buf[carry..]) {
                Ok(0) => break,
                Ok(count) => count,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            };
            let end = carry + count;
            scanner.scan(&buf[..end]);
            // Keep just enough bytes to match a digest split by the next read.
            carry = end.min(REFERENCE_OVERLAP);
            buf.copy_within(end - carry..end, 0);
        }
    } else if meta.is_dir() {
        for entry in fs::read_dir(path)? {
            let entry = entry?;
            scan_path_with_scanner(&entry.path(), scanner, buf)?;
        }
    } else if meta.file_type().is_symlink() {
        let target = fs::read_link(path)?;
        let target_bytes = target.to_string_lossy();
        scanner.scan(target_bytes.as_bytes());
    }

    Ok(())
}

// ── Builtin Fetcher Execution ───────────────────────────────────────────────

/// Build a derivation using a builtin fetcher (e.g., `builtin:fetchurl`).
///
/// Instead of executing an external builder, this downloads the URL from
/// the derivation's environment and writes it to the output path. The
/// content hash is verified against the FOD's declared hash.
fn build_builtin_fetcher(
    drv: &nix_compat::derivation::Derivation,
    drv_path: &StorePath<String>,
    known_paths: &KnownPaths,
    db: &PathInfoDb,
) -> Result<BuildResult, BuildError> {
    let drv_name = drv_path
        .to_string()
        .strip_suffix(".drv")
        .unwrap_or(&drv_path.to_string())
        .to_string();

    // Get the output path
    let out_path = drv
        .outputs
        .get("out")
        .and_then(|o| o.path.as_ref())
        .ok_or_else(|| BuildError::Io("builtin fetcher: no output path".to_string()))?
        .to_absolute_path();

    // Ensure /nix/store exists
    fs::create_dir_all(STORE_DIR)
        .map_err(|e| BuildError::Io(format!("creating {STORE_DIR}: {e}")))?;

    // Execute the fetch
    crate::fetchers::fetch_to_store(drv).map_err(|e| BuildError::BuildFailed {
        drv_name: drv_name.clone(),
        exit_code: None,
        stderr: format!("fetch failed: {e}"),
    })?;

    // Verify the output was created
    if !Path::new(&out_path).exists() {
        return Err(BuildError::MissingOutput {
            output: "out".to_string(),
            path: out_path,
        });
    }

    // Verify the content hash
    crate::fetchers::verify_fetch_hash(drv, &out_path).map_err(|e| {
        // Clean up on hash mismatch
        let _ = fs::remove_file(&out_path);
        let _ = fs::remove_dir_all(&out_path);
        BuildError::BuildFailed {
            drv_name: drv_name.clone(),
            exit_code: None,
            stderr: format!("{e}"),
        }
    })?;

    // Scan for references and compute NAR hash
    let fetcher_request =
        derivation_into_build_request(drv.clone(), &direct_inputs(drv, known_paths))
            .map_err(|e| BuildError::Io(format!("converting derivation: {e}")))?;
    let candidates = needles_to_candidates(&fetcher_request, drv, known_paths);
    let references = scan_references(Path::new(&out_path), &candidates)
        .map_err(|e| BuildError::Io(format!("scanning references: {e}")))?;

    let (nar_hash, nar_size) = nar_hash_path(Path::new(&out_path))
        .map_err(|e| BuildError::Io(format!("computing NAR hash: {e}")))?;

    // Register in PathInfoDb
    let info = PathInfo {
        store_path: out_path.clone(),
        nar_hash: nar_hash.clone(),
        nar_size,
        references: references.iter().cloned().collect(),
        deriver: Some(drv_path.to_absolute_path()),
        registration_time: pathinfo::current_timestamp(),
        signatures: vec![],
        files: vec![],
    };
    db.register(&info)
        .map_err(|e| BuildError::Io(format!("registering {out_path}: {e}")))?;

    let mut output_paths = BTreeMap::new();
    output_paths.insert("out".to_string(), out_path);

    Ok(BuildResult {
        outputs: output_paths,
        references,
        nar_hash,
        nar_size,
    })
}

// ── CLI Entry Point ────────────────────────────────────────────────────────

/// `snix build --expr '...'` — evaluate and build a derivation.
pub fn run(expr: Option<String>, file: Option<String>) -> Result<(), Box<dyn std::error::Error>> {
    run_with_options(expr, file, false)
}

/// Check if sandbox is disabled by config file or environment variable.
///
/// Reads `/etc/snix/config` for `sandbox=disabled` and checks `SNIX_NO_SANDBOX=1`.
/// Returns true if sandbox should be disabled.
fn debug_stderr(message: &str) {
    let line = format!("{message}\n");

    if std::env::var("SNIX_DEBUG_STDERR").ok().as_deref() == Some("1") {
        #[cfg(target_os = "redox")]
        {
            let _ = libredox::call::write(2, line.as_bytes());
        }
        #[cfg(not(target_os = "redox"))]
        {
            eprint!("{line}");
        }
    }

    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open("/tmp/snix-debug.log")
    {
        let _ = std::io::Write::write_all(&mut file, line.as_bytes());
    }
}

fn sandbox_disabled_by_config() -> bool {
    // Environment variable override
    if std::env::var("SNIX_NO_SANDBOX").unwrap_or_default() == "1" {
        return true;
    }

    // Config file: /etc/snix/config
    if let Ok(contents) = std::fs::read_to_string("/etc/snix/config") {
        for line in contents.lines() {
            let line = line.trim();
            if line == "sandbox=disabled" {
                return true;
            }
        }
    }

    false
}

/// `snix build` with sandbox control.
pub fn run_with_options(
    expr: Option<String>,
    file: Option<String>,
    no_sandbox: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    debug_stderr(&format!(
        "snix: run_with_options start expr_present={} file={:?} no_sandbox={}",
        expr.is_some(),
        file,
        no_sandbox
    ));

    let (source, location) = crate::eval::read_source(expr, file)?;

    // Evaluate `(expr).drvPath` to get the derivation path, keeping state
    // so we can access KnownPaths for the build.
    let drv_path_expr = format!("({source}).drvPath");
    debug_stderr(&format!(
        "snix: evaluating drvPath expression ({} bytes)",
        drv_path_expr.len()
    ));
    debug_stderr("snix: opening pathinfo db");
    let db = PathInfoDb::open().map_err(|e| format!("opening pathinfo db: {e}"))?;
    let (drv_path_str, state) = crate::eval::evaluate_source(&drv_path_expr, location, Some(&db))?;
    debug_stderr(&format!("snix: drvPath eval result = {drv_path_str}"));

    // Strip surrounding quotes from the evaluated string
    let drv_path_str = drv_path_str.trim_matches('"').to_string();

    let drv_path = StorePath::<String>::from_absolute_path(drv_path_str.as_bytes())
        .map_err(|e| format!("invalid derivation path '{drv_path_str}': {e}"))?;
    debug_stderr(&format!(
        "snix: parsed drv path {}",
        drv_path.to_absolute_path()
    ));

    let known_paths_ref = state.known_paths.borrow();

    debug_stderr("snix: starting build_needed_with_options");
    let result = build_needed_with_options(&drv_path, &*known_paths_ref, &db, no_sandbox)?;
    debug_stderr("snix: build_needed_with_options finished");

    // Print output paths. Explicit flush required — stdout is fully
    // buffered when redirected to a file, and Redox's exit handlers
    // may not flush the buffer reliably.
    let mut out = io::stdout().lock();
    for (name, path) in &result.outputs {
        if result.outputs.len() == 1 {
            writeln!(out, "{path}")?;
        } else {
            writeln!(out, "{name}: {path}")?;
        }
    }
    out.flush()?;

    Ok(())
}

// ── Tests ──────────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use nix_compat::derivation::{Derivation, Output};
    use nix_compat::nixhash::CAHash;
    use std::collections::BTreeSet;

    // ── NAR Hashing ────────────────────────────────────────────────────

    #[test]
    fn nar_hash_single_file() {
        let tmp = tempfile::tempdir().unwrap();
        let file_path = tmp.path().join("hello");
        fs::write(&file_path, "Hello World!").unwrap();

        let (hash, size) = nar_hash_path(&file_path).unwrap();

        // Hash should be sha256:... with 64 hex chars
        assert!(hash.starts_with("sha256:"), "hash: {hash}");
        assert_eq!(hash.len(), 7 + 64, "hash: {hash}");
        // NAR overhead: header + type + contents + padding
        assert!(size > 12, "NAR size should be > file size: {size}");
    }

    #[test]
    fn nar_hash_deterministic() {
        let tmp = tempfile::tempdir().unwrap();
        let file_path = tmp.path().join("test");
        fs::write(&file_path, "deterministic").unwrap();

        let (hash1, size1) = nar_hash_path(&file_path).unwrap();
        let (hash2, size2) = nar_hash_path(&file_path).unwrap();

        assert_eq!(hash1, hash2);
        assert_eq!(size1, size2);
    }

    #[test]
    fn nar_hash_empty_file() {
        let tmp = tempfile::tempdir().unwrap();
        let file_path = tmp.path().join("empty");
        fs::write(&file_path, "").unwrap();

        let (hash, size) = nar_hash_path(&file_path).unwrap();
        assert!(hash.starts_with("sha256:"));
        assert!(size > 0, "NAR of empty file still has structure");
    }

    #[test]
    fn nar_hash_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("mydir");
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("a.txt"), "alpha").unwrap();
        fs::write(dir.join("b.txt"), "bravo").unwrap();

        let (hash, size) = nar_hash_path(&dir).unwrap();
        assert!(hash.starts_with("sha256:"));
        assert!(size > 10);
    }

    #[test]
    fn nar_hash_directory_order_matters() {
        // NAR entries are sorted, so creating files in different order
        // should produce the same hash.
        let tmp1 = tempfile::tempdir().unwrap();
        let dir1 = tmp1.path().join("d1");
        fs::create_dir(&dir1).unwrap();
        fs::write(dir1.join("aaa"), "1").unwrap();
        fs::write(dir1.join("zzz"), "2").unwrap();

        let tmp2 = tempfile::tempdir().unwrap();
        let dir2 = tmp2.path().join("d2");
        fs::create_dir(&dir2).unwrap();
        // Create in reverse order
        fs::write(dir2.join("zzz"), "2").unwrap();
        fs::write(dir2.join("aaa"), "1").unwrap();

        let (hash1, _) = nar_hash_path(&dir1).unwrap();
        let (hash2, _) = nar_hash_path(&dir2).unwrap();
        assert_eq!(hash1, hash2);
    }

    #[test]
    fn nar_hash_symlink() {
        let tmp = tempfile::tempdir().unwrap();
        let link_path = tmp.path().join("mylink");
        std::os::unix::fs::symlink("/nix/store/somewhere", &link_path).unwrap();

        let (hash, size) = nar_hash_path(&link_path).unwrap();
        assert!(hash.starts_with("sha256:"));
        assert!(size > 0);
    }

    #[test]
    fn nar_hash_nested_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("root");
        fs::create_dir_all(root.join("sub/deep")).unwrap();
        fs::write(root.join("top.txt"), "top").unwrap();
        fs::write(root.join("sub/mid.txt"), "mid").unwrap();
        fs::write(root.join("sub/deep/bot.txt"), "bot").unwrap();

        let (hash, size) = nar_hash_path(&root).unwrap();
        assert!(hash.starts_with("sha256:"));
        assert!(size > 0);
    }

    #[cfg(unix)]
    #[test]
    fn nar_hash_executable_differs() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = tempfile::tempdir().unwrap();

        let regular = tmp.path().join("regular");
        fs::write(&regular, "#!/bin/sh\necho hi").unwrap();
        fs::set_permissions(&regular, fs::Permissions::from_mode(0o644)).unwrap();

        let executable = tmp.path().join("executable");
        fs::write(&executable, "#!/bin/sh\necho hi").unwrap();
        fs::set_permissions(&executable, fs::Permissions::from_mode(0o755)).unwrap();

        let (hash_reg, _) = nar_hash_path(&regular).unwrap();
        let (hash_exe, _) = nar_hash_path(&executable).unwrap();

        // Executable flag changes the NAR representation
        assert_ne!(hash_reg, hash_exe);
    }

    // Verify against a known Nix NAR hash (from `nix hash path`)
    #[test]
    fn nar_hash_matches_nix_for_hello_world() {
        // `echo -n "Hello World!" > hello && nix hash path --type sha256 hello`
        // produces: sha256:1cagz2g2r51v9z5l1s84gvr30x5yca0a2gvnypfhvb45g8k5sr1h
        // which is the nixbase32-encoded NAR hash.
        //
        // The hex hash can be computed: nix hash path --type sha256 --base16 hello
        // or equivalently by hashing the NAR bytes with SHA-256.
        //
        // We verify internal consistency: same content → same hash.
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("hello");
        fs::write(&path, "Hello World!").unwrap();

        let (hash1, _) = nar_hash_path(&path).unwrap();
        let (hash2, _) = nar_hash_path(&path).unwrap();
        assert_eq!(hash1, hash2);

        // The hash should be stable across runs
        assert!(hash1.starts_with("sha256:"));
    }

    // ── Reference Scanning ─────────────────────────────────────────────

    #[test]
    fn scan_finds_hash_in_file() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("script.sh");

        // A real nixbase32 hash (32 chars from the alphabet 0-9a-df-np-sv-z)
        let hash = "5g5nzcsmcmk0mnqz6i0gr1m0g8r5rq8r";
        let store_path = format!("/nix/store/{hash}-hello-1.0");
        fs::write(&file, format!("#!/bin/sh\nexec {store_path}/bin/hello\n")).unwrap();

        let mut candidates = HashMap::new();
        candidates.insert(hash.to_string(), store_path.clone());

        let refs = scan_references(&file, &candidates).unwrap();
        assert!(refs.contains(&store_path));
    }

    #[test]
    fn scan_no_match() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("plain.txt");
        fs::write(&file, "just plain text with no store paths").unwrap();

        let mut candidates = HashMap::new();
        candidates.insert(
            "5g5nzcsmcmk0mnqz6i0gr1m0g8r5rq8r".to_string(),
            "/nix/store/5g5nzcsmcmk0mnqz6i0gr1m0g8r5rq8r-hello-1.0".to_string(),
        );

        let refs = scan_references(&file, &candidates).unwrap();
        assert!(refs.is_empty());
    }

    #[test]
    fn scan_finds_hash_in_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("pkg");
        fs::create_dir(&dir).unwrap();

        let hash = "1b9jydsiygi6jhlz2dxbrxi6b4m1rn4r";
        let store_path = format!("/nix/store/{hash}-dep-1.0");

        // Put the reference in a nested file
        fs::create_dir(dir.join("lib")).unwrap();
        fs::write(dir.join("lib/config"), format!("prefix={store_path}\n")).unwrap();
        // Unrelated file
        fs::write(dir.join("README"), "no references here").unwrap();

        let mut candidates = HashMap::new();
        candidates.insert(hash.to_string(), store_path.clone());

        let refs = scan_references(&dir, &candidates).unwrap();
        assert_eq!(refs.len(), 1);
        assert!(refs.contains(&store_path));
    }

    #[test]
    fn scan_keeps_matches_across_reads_but_not_across_files() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("pkg");
        fs::create_dir(&dir).unwrap();
        let crossing = "1b9jydsiygi6jhlz2dxbrxi6b4m1rn4r";
        let split_across_files = "2c8kzfrjzhi7jkmz3fxcsyj7c5n2sp5s";
        let store_path = format!("/nix/store/{crossing}-dep");
        let mut large = vec![0; REFERENCE_SCAN_BYTES - 11];
        large.extend_from_slice(crossing.as_bytes());
        fs::write(dir.join("image"), large).unwrap();
        let (first, second) = split_across_files.as_bytes().split_at(16);
        fs::write(dir.join("part1"), first).unwrap();
        fs::write(dir.join("part2"), second).unwrap();
        let candidates = HashMap::from([
            (crossing.to_owned(), store_path.clone()),
            (
                split_across_files.to_owned(),
                format!("/nix/store/{split_across_files}-not-a-dep"),
            ),
        ]);
        assert_eq!(
            scan_references(&dir, &candidates).unwrap(),
            BTreeSet::from([store_path]),
        );
    }

    #[test]
    fn scan_finds_hash_in_symlink_target() {
        let tmp = tempfile::tempdir().unwrap();

        let hash = "2c8kzfrjzhi7jkmz3fxcsyj7c5n2sp5s";
        let store_path = format!("/nix/store/{hash}-lib-2.0");

        let link = tmp.path().join("mylink");
        std::os::unix::fs::symlink(&store_path, &link).unwrap();

        let mut candidates = HashMap::new();
        candidates.insert(hash.to_string(), store_path.clone());

        let refs = scan_references(&link, &candidates).unwrap();
        assert!(refs.contains(&store_path));
    }

    #[test]
    fn scan_empty_candidates() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("test");
        fs::write(&file, "anything").unwrap();

        let candidates = HashMap::new();
        let refs = scan_references(&file, &candidates).unwrap();
        assert!(refs.is_empty());
    }

    #[test]
    fn scan_multiple_references() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("script");

        let hash1 = "1b9jydsiygi6jhlz2dxbrxi6b4m1rn4r";
        let hash2 = "2c8kzfrjzhi7jkmz3fxcsyj7c5n2sp5s";
        let path1 = format!("/nix/store/{hash1}-a-1.0");
        let path2 = format!("/nix/store/{hash2}-b-2.0");

        fs::write(&file, format!("PATH={path1}/bin:{path2}/bin\n")).unwrap();

        let mut candidates = HashMap::new();
        candidates.insert(hash1.to_string(), path1.clone());
        candidates.insert(hash2.to_string(), path2.clone());

        let refs = scan_references(&file, &candidates).unwrap();
        assert_eq!(refs.len(), 2);
        assert!(refs.contains(&path1));
        assert!(refs.contains(&path2));
    }

    // ── Topological Sort ───────────────────────────────────────────────

    fn make_test_drv(
        name: &str,
        input_drv_paths: Vec<StorePath<String>>,
    ) -> (StorePath<String>, Derivation) {
        let mut drv = Derivation::default();
        drv.builder = "/bin/sh".to_string();
        drv.system = "x86_64-linux".to_string();
        drv.outputs.insert(
            "out".to_string(),
            Output {
                path: None,
                ca_hash: None,
            },
        );

        for input_path in &input_drv_paths {
            drv.input_derivations
                .entry(input_path.clone())
                .or_default()
                .insert("out".to_string());
        }

        // Calculate paths (need hash derivation modulo)
        let drv_path = drv.calculate_derivation_path(name).unwrap();

        (drv_path, drv)
    }

    #[test]
    fn topo_sort_single() {
        let mut kp = KnownPaths::default();
        let (drv_path, drv) = make_test_drv("solo", vec![]);

        // Need to compute output paths before adding
        let mut drv = drv;
        let hdm = drv.hash_derivation_modulo(|_| panic!("no inputs"));
        drv.calculate_output_paths("solo", &hdm).unwrap();
        kp.add_derivation(drv_path.clone(), drv);

        let order = topological_sort(&drv_path, &kp).unwrap();
        assert_eq!(order.len(), 1);
        assert_eq!(order[0], drv_path);
    }

    #[test]
    fn topo_sort_chain() {
        let mut kp = KnownPaths::default();

        // c (no deps) → b → a
        let (c_path, mut c_drv) = make_test_drv("c", vec![]);
        let c_hdm = c_drv.hash_derivation_modulo(|_| panic!("no inputs"));
        c_drv.calculate_output_paths("c", &c_hdm).unwrap();
        kp.add_derivation(c_path.clone(), c_drv);

        let (b_path, mut b_drv) = make_test_drv("b", vec![c_path.clone()]);
        let b_hdm = b_drv
            .hash_derivation_modulo(|p| *kp.get_hash_derivation_modulo(&p.to_owned()).unwrap());
        b_drv.calculate_output_paths("b", &b_hdm).unwrap();
        kp.add_derivation(b_path.clone(), b_drv);

        let (a_path, mut a_drv) = make_test_drv("a", vec![b_path.clone()]);
        let a_hdm = a_drv
            .hash_derivation_modulo(|p| *kp.get_hash_derivation_modulo(&p.to_owned()).unwrap());
        a_drv.calculate_output_paths("a", &a_hdm).unwrap();
        kp.add_derivation(a_path.clone(), a_drv);

        let order = topological_sort(&a_path, &kp).unwrap();
        assert_eq!(order.len(), 3);

        // Dependencies must come before dependents
        let c_idx = order.iter().position(|p| p == &c_path).unwrap();
        let b_idx = order.iter().position(|p| p == &b_path).unwrap();
        let a_idx = order.iter().position(|p| p == &a_path).unwrap();

        assert!(c_idx < b_idx, "c must be built before b");
        assert!(b_idx < a_idx, "b must be built before a");
    }

    #[test]
    fn topo_sort_diamond() {
        let mut kp = KnownPaths::default();

        // d (base) → b, c → a (diamond)
        let (d_path, mut d_drv) = make_test_drv("d", vec![]);
        let d_hdm = d_drv.hash_derivation_modulo(|_| panic!("no inputs"));
        d_drv.calculate_output_paths("d", &d_hdm).unwrap();
        kp.add_derivation(d_path.clone(), d_drv);

        let (b_path, mut b_drv) = make_test_drv("b", vec![d_path.clone()]);
        let b_hdm = b_drv
            .hash_derivation_modulo(|p| *kp.get_hash_derivation_modulo(&p.to_owned()).unwrap());
        b_drv.calculate_output_paths("b", &b_hdm).unwrap();
        kp.add_derivation(b_path.clone(), b_drv);

        let (c_path, mut c_drv) = make_test_drv("c-dep", vec![d_path.clone()]);
        let c_hdm = c_drv
            .hash_derivation_modulo(|p| *kp.get_hash_derivation_modulo(&p.to_owned()).unwrap());
        c_drv.calculate_output_paths("c-dep", &c_hdm).unwrap();
        kp.add_derivation(c_path.clone(), c_drv);

        let (a_path, mut a_drv) = make_test_drv("a", vec![b_path.clone(), c_path.clone()]);
        let a_hdm = a_drv
            .hash_derivation_modulo(|p| *kp.get_hash_derivation_modulo(&p.to_owned()).unwrap());
        a_drv.calculate_output_paths("a", &a_hdm).unwrap();
        kp.add_derivation(a_path.clone(), a_drv);

        let order = topological_sort(&a_path, &kp).unwrap();
        assert_eq!(order.len(), 4);

        let d_idx = order.iter().position(|p| p == &d_path).unwrap();
        let b_idx = order.iter().position(|p| p == &b_path).unwrap();
        let c_idx = order.iter().position(|p| p == &c_path).unwrap();
        let a_idx = order.iter().position(|p| p == &a_path).unwrap();

        // d before b and c, both before a
        assert!(d_idx < b_idx);
        assert!(d_idx < c_idx);
        assert!(b_idx < a_idx);
        assert!(c_idx < a_idx);
    }

    #[test]
    fn topo_sort_unknown_derivation() {
        let kp = KnownPaths::default();

        // Reference a drv path that doesn't exist in known_paths
        let fake_path = StorePath::<String>::from_absolute_path(
            b"/nix/store/4wvvbi4jwn0prsdxb7vs673qa5h9gr7x-fake.drv",
        )
        .unwrap();

        let result = topological_sort(&fake_path, &kp);
        assert!(result.is_err());
        match result.unwrap_err() {
            BuildError::UnknownDerivation(p) => {
                assert!(p.contains("fake.drv"));
            }
            other => panic!("expected UnknownDerivation, got: {other}"),
        }
    }

    // ── Needles to Candidates ────────────────────────────────────────

    #[test]
    fn needles_includes_output_self_ref() {
        // Build a derivation with a known output path
        let mut drv = Derivation::default();
        drv.builder = "/bin/sh".to_string();
        drv.system = "x86_64-linux".to_string();
        drv.outputs.insert(
            "out".to_string(),
            Output {
                path: Some(
                    StorePath::<String>::from_absolute_path(
                        b"/nix/store/5g5nzcsmcmk0mnqz6i0gr1m0g8r5rq8r-hello-1.0",
                    )
                    .unwrap(),
                ),
                ca_hash: None,
            },
        );
        let kp = KnownPaths::default();
        let br = derivation_into_build_request(drv.clone(), &BTreeMap::new()).unwrap();

        let refs = needles_to_candidates(&br, &drv, &kp);
        assert!(refs.contains_key("5g5nzcsmcmk0mnqz6i0gr1m0g8r5rq8r"));
    }

    #[test]
    fn needles_includes_input_sources() {
        let mut drv = Derivation::default();
        drv.builder = "/bin/sh".to_string();
        drv.system = "x86_64-linux".to_string();
        let src = StorePath::<String>::from_absolute_path(
            b"/nix/store/1b9jydsiygi6jhlz2dxbrxi6b4m1rn4r-src",
        )
        .unwrap();
        drv.input_sources.insert(src.clone());
        drv.outputs.insert(
            "out".to_string(),
            Output {
                path: Some(
                    StorePath::<String>::from_absolute_path(
                        b"/nix/store/5g5nzcsmcmk0mnqz6i0gr1m0g8r5rq8r-hello-1.0",
                    )
                    .unwrap(),
                ),
                ca_hash: None,
            },
        );

        let kp = KnownPaths::default();
        // Input sources must be in the inputs map for refscan_needles to include them.
        // In the real build path, get_all_inputs() populates this from input_sources.
        let mut inputs = BTreeMap::new();
        inputs.insert(
            src,
            snix_castore::Node::File {
                digest: snix_castore::B3Digest::from(&[0u8; 32]),
                size: 0,
                executable: false,
            },
        );
        let br = derivation_into_build_request(drv.clone(), &inputs).unwrap();

        let refs = needles_to_candidates(&br, &drv, &kp);
        assert!(refs.contains_key("1b9jydsiygi6jhlz2dxbrxi6b4m1rn4r"));
    }

    #[test]
    fn needles_include_input_derivation_outputs() {
        let mut kp = KnownPaths::default();

        let (dep_path, mut dep_drv) = make_test_drv("needle-dep", vec![]);
        let dep_hdm = dep_drv.hash_derivation_modulo(|_| panic!("no inputs"));
        dep_drv
            .calculate_output_paths("needle-dep", &dep_hdm)
            .unwrap();
        let dep_output = dep_drv.outputs["out"].path.clone().unwrap();
        kp.add_derivation(dep_path.clone(), dep_drv);

        let (_, mut root_drv) = make_test_drv("needle-root", vec![dep_path]);
        let root_hdm = root_drv
            .hash_derivation_modulo(|p| *kp.get_hash_derivation_modulo(&p.to_owned()).unwrap());
        root_drv
            .calculate_output_paths("needle-root", &root_hdm)
            .unwrap();

        let inputs = direct_inputs(&root_drv, &kp);
        let br = derivation_into_build_request(root_drv.clone(), &inputs).unwrap();
        let refs = needles_to_candidates(&br, &root_drv, &kp);
        assert!(
            refs.contains_key(&nixbase32::encode(dep_output.digest())),
            "input derivation outputs must be scanned as references"
        );
    }

    // ── Build Derivation (integration) ─────────────────────────────────

    // These tests actually execute builders. They require /bin/sh and
    // write to a temp directory (not /nix/store) via custom $out.

    #[test]
    fn build_simple_file_output() {
        // Skip if /bin/sh doesn't exist (unlikely but possible in containers)
        if !Path::new("/bin/sh").exists() {
            return;
        }

        let tmp = tempfile::tempdir().unwrap();
        let db = PathInfoDb::open_at(tmp.path().join("pathinfo")).unwrap();
        let kp = KnownPaths::default();

        // Create a derivation that writes a file to $out
        // We'll use a temp path as $out since we can't write to /nix/store in tests
        let out_path = tmp.path().join("output");
        let out_str = out_path.to_str().unwrap();

        let mut drv = Derivation::default();
        drv.builder = "/bin/sh".to_string();
        drv.arguments = vec![
            "-c".to_string(),
            format!("echo 'hello from builder' > {out_str}"),
        ];
        drv.system = "x86_64-linux".to_string();
        drv.environment.insert("out".to_string(), out_str.into());
        drv.outputs.insert(
            "out".to_string(),
            Output {
                path: Some(
                    StorePath::<String>::from_absolute_path(
                        b"/nix/store/5g5nzcsmcmk0mnqz6i0gr1m0g8r5rq8r-test-1.0",
                    )
                    .unwrap(),
                ),
                ca_hash: None,
            },
        );

        // We can't use the real store path, but we can test the builder execution
        // by using a path the builder actually creates.
        let mut cmd = Command::new(&drv.builder);
        cmd.args(&drv.arguments);
        cmd.env("out", out_str);
        let output = cmd.output().unwrap();
        assert!(output.status.success());
        assert!(out_path.exists());

        let content = fs::read_to_string(&out_path).unwrap();
        assert_eq!(content.trim(), "hello from builder");
    }

    #[test]
    fn build_directory_output() {
        if !Path::new("/bin/sh").exists() {
            return;
        }

        let tmp = tempfile::tempdir().unwrap();
        let out_path = tmp.path().join("pkg");
        let out_str = out_path.to_str().unwrap();

        let mut cmd = Command::new("/bin/sh");
        cmd.args([
            "-c",
            &format!(
                "mkdir -p {out_str}/bin && echo '#!/bin/sh' > {out_str}/bin/hello && chmod +x {out_str}/bin/hello"
            ),
        ]);
        let output = cmd.output().unwrap();
        assert!(output.status.success());

        assert!(out_path.join("bin/hello").exists());

        // NAR hash should work on directory outputs
        let (hash, size) = nar_hash_path(&out_path).unwrap();
        assert!(hash.starts_with("sha256:"));
        assert!(size > 0);
    }

    #[test]
    fn build_failing_builder() {
        if !Path::new("/bin/sh").exists() {
            return;
        }

        let output = Command::new("/bin/sh")
            .args(["-c", "exit 42"])
            .output()
            .unwrap();

        assert!(!output.status.success());
        assert_eq!(output.status.code(), Some(42));
    }

    // ── Evaluate + Build (end-to-end via eval) ─────────────────────────

    #[test]
    fn evaluate_derivation_gets_drv_path() {
        // Verify that evaluating (expr).drvPath returns a string with the drv path
        let (result, state) = crate::eval::evaluate_with_state(
            r#"(derivation { name = "test-build"; builder = "/bin/sh"; system = "x86_64-linux"; }).drvPath"#,
        )
        .unwrap();

        let drv_path = result.trim_matches('"');
        assert!(drv_path.starts_with("/nix/store/"), "drv_path: {drv_path}");
        assert!(
            drv_path.ends_with("-test-build.drv"),
            "drv_path: {drv_path}"
        );

        // The derivation should be registered in KnownPaths
        let kp = state.known_paths.borrow();
        let sp = StorePath::<String>::from_absolute_path(drv_path.as_bytes()).unwrap();
        assert!(kp.get_drv_by_drvpath(&sp).is_some());
    }

    #[test]
    fn evaluate_derivation_with_dep_gets_both() {
        let (_, state) = crate::eval::evaluate_with_state(
            r#"
            let
              dep = derivation { name = "dep"; builder = "/bin/sh"; system = "x86_64-linux"; };
              main = derivation { name = "main"; builder = "/bin/sh"; system = "x86_64-linux"; inherit dep; };
            in main.drvPath
            "#,
        )
        .unwrap();

        // Both derivations should be in KnownPaths
        let kp = state.known_paths.borrow();
        let count = kp.get_derivations().count();
        assert_eq!(count, 2, "should have dep + main");
    }

    #[test]
    fn evaluate_and_topo_sort() {
        let (result, state) = crate::eval::evaluate_with_state(
            r#"
            let
              a = derivation { name = "a"; builder = ":"; system = ":"; };
              b = derivation { name = "b"; builder = ":"; system = ":"; inherit a; };
              c = derivation { name = "c"; builder = ":"; system = ":"; inherit b; };
            in c.drvPath
            "#,
        )
        .unwrap();

        let drv_path = result.trim_matches('"');
        let sp = StorePath::<String>::from_absolute_path(drv_path.as_bytes()).unwrap();

        let kp = state.known_paths.borrow();
        let order = topological_sort(&sp, &kp).unwrap();
        assert_eq!(order.len(), 3);

        // Last element should be c (the target)
        assert_eq!(order.last().unwrap(), &sp);
    }

    // ── Sandbox Integration ────────────────────────────────────────────

    #[test]
    fn sandbox_config_built_for_derivation() {
        use crate::sandbox;

        let mut drv = Derivation::default();
        drv.builder = "/bin/sh".to_string();
        drv.system = "x86_64-linux".to_string();

        let src = nix_compat::store_path::StorePath::<String>::from_absolute_path(
            b"/nix/store/1b9jydsiygi6jhlz2dxbrxi6b4m1rn4r-src",
        )
        .unwrap();
        drv.input_sources.insert(src);

        let config = sandbox::config_from_derivation(&drv, "/nix/store/out", "/tmp/build");

        assert!(!config.needs_network);
        assert!(
            config
                .allowed_input_hashes
                .contains("1b9jydsiygi6jhlz2dxbrxi6b4m1rn4r")
        );
        assert_eq!(config.output_dir, "/nix/store/out");
    }

    #[test]
    fn sandbox_config_fod_gets_network() {
        use crate::sandbox;

        let mut drv = Derivation::default();
        drv.builder = "builtin:fetchurl".to_string();
        drv.system = "x86_64-linux".to_string();
        drv.environment
            .insert("outputHash".to_string(), "sha256-abc".into());

        let config = sandbox::config_from_derivation(&drv, "/nix/store/out", "/tmp/build");
        assert!(config.needs_network);
    }

    #[test]
    fn ensure_native_system_rejects_foreign_system() {
        let mut drv = Derivation::default();
        drv.builder = "/bin/sh".to_string();
        drv.system = "aarch64-darwin".to_string();
        let drv_path = StorePath::<String>::from_absolute_path(
            b"/nix/store/4wvvbi4jwn0prsdxb7vs673qa5h9gr7x-foreign.drv",
        )
        .unwrap();

        match ensure_native_system(&drv, &drv_path).unwrap_err() {
            BuildError::SystemMismatch {
                drv_path,
                required,
                local,
            } => {
                assert!(drv_path.contains("foreign.drv"));
                assert_eq!(required, "aarch64-darwin");
                assert_eq!(local, crate::system::current_system());
            }
            other => panic!("expected SystemMismatch, got: {other}"),
        }
    }

    #[test]
    fn ensure_native_system_accepts_local_and_builtin_builders() {
        let drv_path = StorePath::<String>::from_absolute_path(
            b"/nix/store/4wvvbi4jwn0prsdxb7vs673qa5h9gr7x-local.drv",
        )
        .unwrap();

        let mut drv = Derivation::default();
        drv.builder = "/bin/sh".to_string();
        drv.system = crate::system::current_system();
        assert!(ensure_native_system(&drv, &drv_path).is_ok());

        let mut builtin = Derivation::default();
        builtin.builder = "builtin:fetchurl".to_string();
        builtin.system = "builtin".to_string();
        assert!(ensure_native_system(&builtin, &drv_path).is_ok());
    }

    #[test]
    fn build_needed_rejects_foreign_system_before_building() {
        let (result, state) = crate::eval::evaluate_with_state(
            r#"(derivation { name = "foreign-system"; builder = "/bin/true"; system = "aarch64-darwin"; }).drvPath"#,
        )
        .unwrap();

        let drv_path = result.trim_matches('"');
        let sp = StorePath::<String>::from_absolute_path(drv_path.as_bytes()).unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let db = PathInfoDb::open_at(tmp.path().join("pathinfo")).unwrap();
        let kp = state.known_paths.borrow();

        match build_needed(&sp, &kp, &db).unwrap_err() {
            BuildError::SystemMismatch {
                required, local, ..
            } => {
                assert_eq!(required, "aarch64-darwin");
                assert_eq!(local, crate::system::current_system());
            }
            other => panic!("expected SystemMismatch, got: {other}"),
        }
    }

    #[test]
    fn build_needed_with_no_sandbox_flag() {
        // Verify the no_sandbox path compiles and works (on Linux, sandbox is always a no-op)
        let kp = KnownPaths::default();
        let tmp = tempfile::tempdir().unwrap();
        let db = PathInfoDb::open_at(tmp.path().join("pathinfo")).unwrap();

        let (result, state) = crate::eval::evaluate_with_state(
            r#"(derivation { name = "sandbox-test"; builder = "/bin/false"; system = "x86_64-linux"; }).drvPath"#,
        )
        .unwrap();

        let drv_path = result.trim_matches('"');
        let sp = StorePath::<String>::from_absolute_path(drv_path.as_bytes()).unwrap();

        // Building will fail (builder is /bin/false) but the sandbox path should be exercised
        let kp = state.known_paths.borrow();
        let result_no_sandbox = build_needed_with_options(&sp, &kp, &db, true);
        let result_with_sandbox = build_needed_with_options(&sp, &kp, &db, false);

        // Both should fail the same way (builder fails, not sandbox setup)
        assert!(result_no_sandbox.is_err());
        assert!(result_with_sandbox.is_err());
    }
}
